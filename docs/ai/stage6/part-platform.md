# 阶段 6（P2）实施计划：平台能力部分（R2）

日期：2026-12-21。只读调研结果，不改源码。工具规格（25 个 P2 工具、url_fetch / web_search / 附件工具的 schema 与处理器）见 `docs/ai/stage6/part-tools.md`（R1），这里不重复。

**约定**

- 路径：Metcatty 相对仓库根目录；Netcatty 相对 `/Users/zzz/Desktop/mycode/Netcatty/Netcatty/`，前缀写作 `NC:`。
- 证据格式是 `file:line`。行号以 2026-12-21 的工作区为准。“附录 D/E/F”分别指 `docs/ai/spec-appendix-safety.md`、`spec-appendix-prompt-context.md`、`spec-appendix-ui.md`。
- 本机只有 Command Line Tools：视图状态写 `@ViewState`（`typealias ViewState = SwiftUI.State`）；测试用 `swift run core-checks`，不用 XCTest。
- 回归命令：`swift build`、`swift build -c release`、`swift run core-checks`、`scripts/ai-e2e.sh`、`scripts/ai-chat-selftest.sh`。

**目录**

1. 主机级 `Host.aiMode`
2. 授权规则导入导出（与 Netcatty 互通）
3. 可逆假名隐私模式，以及设置页“AI 隐私 / 聊天快捷入口”
4. 作用域：工作区、全局、`/chats`、`/rebind`、hostIds 续接
5. 上下文管理 P2
6. 网络搜索设置页
7. 界面细节
8. 阶段 5 遗留项的归属
9. 批次划分（B0 + 4 个并行批次）、文件归属、验收
10. 跨部分契约（已在看板 #3 发布，R1 在 #4 确认）
11. 未确认项

---

## 1. 主机级 `Host.aiMode`

### 1.1 现状

| 项 | 现状 | 证据 |
|---|---|---|
| 模式类型 | `AIPermissionMode { observer, confirm, auto }`，已经有 `strictness` 和 `stricter(_:_:)`（observer > confirm > auto） | `Sources/MetcattyCore/AI/AISafety.swift:17-33` |
| Host 模型 | 没有 AI 字段。有显式 `CodingKeys` 和手写的宽松 `init(from:)`；编码是根据 CodingKeys 自动合成的 | `Sources/MetcattyCore/Models.swift:102-228`（CodingKeys 在 177-184，解码在 186-227） |
| 别名 | `typealias Host = MetcattyCore.Host` | `Sources/Metcatty/App/TypeAliases.swift:6` |
| 门禁读取点（都只读全局） | `terminal_execute` 用 `let mode = settings.permissionMode`；`evaluateTool` 同样；system prompt 用 `permissionMode: settings.permissionMode` | `Sources/Metcatty/AI/AIAgentTools.swift:214`、`:357`、`:69` |
| P1 工具传 hostId | 7 处 `evaluateTool` 调用都已传 `hostId: hostIdOf(session)` 或 `rule.hostId` | `Sources/Metcatty/AI/Tools/P1ToolHandlers.swift:343,489,872,980,1029,1048,1079` |
| 主机编辑界面 | 分节 Form：General / Connection / Proxy / Authentication / MFA / Jump / Terminal / Advanced / Notes | `Sources/Metcatty/Vault/HostEditor.swift:51-61`、`:88-263` |
| Netcatty 导入 | `NetcattyImporter` 不解析 `ai.*`；`VaultStore.merge` 按 id 把整条主机记录替换掉 | `Sources/MetcattyCore/NetcattyImporter.swift`（全文没有 `ai.`）；`Sources/MetcattyCore/VaultStore.swift:273-300` |
| 导入入口 | `AppModel.importNetcatty(from:)` → `vault.merge(result)` | `Sources/Metcatty/App/AppModel.swift:369-384` |

### 1.2 Netcatty 参考

| 内容 | 证据 |
|---|---|
| `HostAIPermission {hostId, mode, allowedCommands?, blockedCommands?, allowFileWrite?, maxConcurrentCommands?}` | `NC:infrastructure/ai/types.ts:290-297` |
| 存储 `netcatty_ai_host_permissions_v1`、默认 `[]`，写入时不清洗 | `NC:infrastructure/config/storageKeys.ts:222`；`NC:application/state/useAIState.ts:139-141,599-623` |
| 进入云同步载荷 `ai.hostPermissions` | `NC:application/syncPayload.ts:636-637,960,1026` |
| **没有界面，也没有任何判定代码读它**（死代码） | 附录 D §4.3–§4.4（全仓 grep 只命中 types / useAIState / syncPayload） |

结论：这一项没有 Netcatty 行为可以照搬。Metcatty 按主规格 §8.6 和附录 D §6.6 自己设计，规则是“只能收紧”。

### 1.3 Metcatty 设计

**字段**

- `Host.aiMode: AIPermissionMode?`，nil 表示跟随全局。`CodingKeys` 加 `aiMode`。
- 解码：`c.lenient(String.self, .aiMode).flatMap(AIPermissionMode.init(rawValue:))`。未知值解成 nil。存着的 `"auto"` 也规范成 nil，因为 auto 永远不会比全局更严，存了也没有意义。
- 编码：合成的 Encodable 对可选值用 `encodeIfPresent`，nil 时不写这个键，所以老版本读新文件没有问题。

**合并规则**

```text
effective(hostId) = hostId == nil ? global
                  : AIPermissionMode.stricter(global, vault.host(id: hostId)?.aiMode ?? global)
```

- 本地 shell（hostId 为 nil）用全局模式（附录 D §6.6）。如果本地会话由 vault 里的“本地”主机打开，`session.hostId` 有值，就同样适用该主机的设置。
- 跳板链只看目标主机，不看跳板主机。
- 全局是 observer 时，任何主机都不会被放宽。

**统一读取接口**（契约，见第 10 节）

```swift
// Sources/Metcatty/AI/Runtime/AIAgentRuntime+Permission.swift（新建）
extension AIAgentRuntime {
    func effectivePermissionMode(hostId: String?) -> AIPermissionMode
    func effectivePermissionMode(for session: TerminalSession?) -> AIPermissionMode   // = hostId(of:)
    /// 作用域内每个会话的生效模式，供 system prompt 与面板显示。
    func permissionOverrides(for chat: AIChatSessionState) -> [(session: TerminalSession, mode: AIPermissionMode)]
}
```

**门禁读取点改造**

| 位置 | 改法 |
|---|---|
| `AIAgentTools.swift:214`（terminal_execute） | `let mode = effectivePermissionMode(for: session)` |
| `AIAgentTools.swift:357`（evaluateTool） | `let mode = effectivePermissionMode(hostId: hostId)`。P1 工具已经传了 hostId，不需要改；R1 的 P2 写工具按 part-tools 的约定传目标主机 id，新建类工具传 nil |
| 审批等待后复检 | 用户在等待期间把主机改成 observer，执行前要重新取一次 `effectivePermissionMode`，变成 observer 就以 blocked 结束（与“执行前复检黑名单”同一位置，`AIAgentTools.swift:281-288`、`:439-447`） |
| 自动模式免卡片 | `mode == .auto` 的判断改用生效模式（`AIAgentTools.swift:241`、`:394`） |
| 已保存的授权 | 生效模式是 observer 时，授权规则也**不能**放行（observer 拦截在授权判断之前，与现有顺序一致） |

**System prompt 的 Permission Mode 段**

- 现状：`CattySystemPrompt.swift:119` 只输出一个模式加三段规则（附录 D §1.4）。这一段在 `## Current Scope` 之后，本来就是动态段，修改它不影响静态前缀缓存（附录 E §1.3、§1.5）。
- 改造：`CattyPromptContext` 加 `hostPermissionOverrides: [CattyPromptHostOverride]`（sessionId、label、mode）。
  - 作用域内所有会话的生效模式相同（含只有一个会话的情况）：标题写生效模式，规则文本用该模式的原文。
  - 生效模式不同：标题写全局模式，规则之后追加一段：

```text
Per-host overrides (stricter than the global mode; set by the user, cannot be relaxed):
- <label> (sessionId <id>): observer — read-only; write tools on this session will be refused.
- <label> (sessionId <id>): confirm — every write needs approval.
```

- 压缩后的重注入消息（第 5 节）中 `Permission mode:` 一行也按同样规则写。

**主机编辑界面**（`Sources/Metcatty/Vault/HostEditor.swift`）

- 在 Advanced 之前新加 `Section("Catty Agent")`，一个 Picker：
  - “跟随全局（当前：确认）”：tag 为 nil，括号里显示全局模式的本地化名称；
  - “确认（写操作需审批）”；
  - “观察者（只读）”。
  - 不提供“自动”。
- 下方说明：“只能比全局设置更严格。全局为观察者时，这里的设置不起作用。”
- 所有协议都显示。串口和 telnet 也有终端会话，同样受约束。

**面板显示**

- 权限芯片（`PermissionModeChip`，阶段 6 拆到 `Sources/Metcatty/AI/Composer/AIComposerPermissionChip.swift`）：作用域里有更严格的主机时，图标旁加一个小锁，tooltip 写“此作用域中 N 台主机受更严格的主机设置约束”。点击仍然修改全局模式，与 Netcatty 芯片语义一致（附录 F §2.15）。
- 审批卡片的目标行：目标主机的生效模式比全局严时，显示“主机设置：确认”。

### 1.4 新建 / 修改的文件

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/Models.swift` | `Host.aiMode` 字段、CodingKeys、解码（只改 Host 段） |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Permission.swift`（新建，B0 建桩） | `effectivePermissionMode`、`permissionOverrides` |
| `Sources/Metcatty/AI/AIAgentTools.swift` | 214/241/357/394 四处改为调用接口（B0 一次性完成） |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Prompt.swift`（新建，B0 把 `systemPrompt(for:)` 搬进来） | 组装 overrides |
| `Sources/MetcattyCore/AI/CattySystemPrompt.swift` | 新字段和覆盖段 |
| `Sources/Metcatty/Vault/HostEditor.swift` | Catty Agent 分节 |
| `Sources/Metcatty/App/AppModel.swift`（只改 `importNetcatty`） | 导入时保留本地已有的 aiMode（见 1.5） |
| `Sources/Metcatty/AI/Composer/AIComposerPermissionChip.swift`（B0 从 AIComposer.swift 搬出） | 小锁和 tooltip |

### 1.5 数据迁移与兼容

| 场景 | 处理 |
|---|---|
| 旧 `vault.json`（没有这个键） | 解码为 nil，行为与现在一致 |
| 新文件被旧版 Metcatty 打开 | 旧版的 Host 解码只读已知键，会忽略 `aiMode`；但旧版保存时会把它丢掉（可接受，降级场景） |
| Netcatty 导入（备份 / SyncPayload） | Netcatty Host 没有这个字段，所以解码为 nil。**不读** `netcatty_ai_host_permissions_v1` / `ai.hostPermissions`（附录 D §6.6）。为防将来 Netcatty 增加同名但语义不同的字段，`NetcattyImporter` 对导入的每台主机显式设 `aiMode = nil` |
| 重复导入同 id 主机 | `VaultStore.merge` 会整条替换，本地设置的 aiMode 会丢。改法：在 `AppModel.importNetcatty` 调 `vault.merge` 之前，把 `result.snapshot.hosts` 中同 id 主机的 aiMode 设为本地已有值。**不改** `VaultStore.swift`，该文件归 R1 的 A1 批次独占（part-tools） |
| AI 写 vault | R1 已确认：`vault_hosts_update` / `create` / `import` 的字段白名单排除 `aiMode`，并加 core-checks 断言（看板 #4）。AI 不能放宽自己的权限 |
| 导出到 Netcatty 格式 | 目前没有找到 Metcatty → Netcatty 的导出路径（未确认，见第 11 节）。如果以后加，导出时去掉 `aiMode` |

### 1.6 验收

- core-checks：
  1. 解码 `{"aiMode":"observer"}` 得到 `.observer`；`"auto"`、`"xxx"` 和缺少这个键都得到 nil。
  2. 编码 nil 时 JSON 里没有 `aiMode` 键。
  3. 生效模式表 3×3（全局 × 主机）全部符合 stricter；hostId 为 nil 时返回全局。
  4. 带 `aiMode` 和 `ai.hostPermissions` 的 Netcatty SyncPayload 导入后 aiMode 为 nil。
  5. 合并时保留本地 aiMode（测试抽出的纯函数 `preserveLocalAIModes(incoming:existing:)`）。
  6. CattySystemPrompt：模式一致时只有一个标题；不一致时出现 overrides 段，并且静态前缀的哈希不变。
- ai-chat-selftest：
  - `hostObserverBlocksWrite`：全局 auto，主机 observer，`terminal_execute` 得到 `Observer mode blocks write operations.`，不出卡片。
  - `hostConfirmOverridesAuto`：全局 auto，主机 confirm，出审批卡片。
  - `grantDoesNotBypassObserver`：有匹配的授权规则，主机 observer 仍然拦截。
- GUI：主机编辑页三个选项和说明；全局切到 observer 后说明文字变化；芯片小锁和 tooltip；审批卡片“主机设置”行。

---

## 2. 授权规则导入导出（与 Netcatty 规则文件互通）

### 2.1 现状

| 项 | 现状 | 证据 |
|---|---|---|
| 模型 | `PermissionGrant {id, capabilityId, hostId?, commandPattern?, isRegex?, createdAt, note?}` | `Sources/MetcattyCore/AI/PermissionGrants.swift:9-33` |
| 读 Netcatty 形状 | `init(from:)` 兼容 `sessionPattern`：`host:<id>` 转为 hostId，`*` 或其他值转为 nil（全局） | `PermissionGrants.swift:41-60` |
| 写出 | 只写 `hostId`，**不写** `sessionPattern` → Netcatty 读入后 `sessionPattern` 缺失会补 `*`，主机级规则因此变成全局规则（**放宽**） | `PermissionGrants.swift:62-71`；`NC:infrastructure/ai/harness/permissionGrants.ts:179-181` |
| 清洗 | `sanitize`：能力 id 去空白、id 截到 64、命令模式里的 `*` / `host:` 丢弃、正则做 ReDoS 检查、空 host 丢弃、note 截到 240 | `PermissionGrants.swift:1526-1575` |
| 匹配 | `isGranted` 要求 `capabilityId` 完全相等（Netcatty 的 `*` 能力不会匹配）；正则只认 `/body/flags`，flags 限 `imsx` | `PermissionGrants.swift:1229-1305,1322-1329,1335-1380` |
| 设置页 | 安全子页有许可记忆表（增、删），**没有**导入导出 | `Sources/Metcatty/App/Settings/AISettingsTab.swift:755-990`（`AISecuritySettingsPage`、`AIAddGrantSheet`） |
| 设置存储 | UserDefaults `ai.permissionGrants`，didSet 时先清洗 | `Sources/Metcatty/AI/Model/AISettingsStore.swift:77-83,115` |

### 2.2 Netcatty 格式（已核实）

```ts
// NC:infrastructure/ai/harness/permissionGrants.ts:7-15
interface PermissionGrantRule {
  id: string; capabilityId: string; sessionPattern: string;   // "*" | "host:<hostId>"
  commandPattern?: string; argsPattern?: Record<string,string>;
  createdAt: number; note?: string;
}
```

| 项 | Netcatty 行为 | 证据 |
|---|---|---|
| 文件 | JSON 数组，`JSON.stringify(payload, null, 2)`，文件名 `netcatty-permission-grants.json` | `NC:components/settings/tabs/ai/PermissionGrantsSettings.tsx:92-101` |
| 导入 | 解析后 `importGrants(parsed, 'replace')` 替换全部规则；解析失败时红字显示错误原文 | `PermissionGrantsSettings.tsx:103-112`；`NC:application/state/useAIPermissionGrantsState.ts:59-62` |
| 清洗 `sanitizePermissionGrants` | 非数组时返回 []；能力为空或属于 fresh-only 时丢弃；id 截到 64，缺失时生成 `grant_<ms>_<6位base36>`；`sessionPattern` 缺失补 `*`；`createdAt` 非有限数用当前时间；`commandPattern` 去空白；`argsPattern` 只保留非空字符串值；`note` 截到 240 | `permissionGrants.ts:163-212` |
| 匹配目标 | `host:` 规则要求 `ctx.hostId === hostId`；能力为 `*` 的规则只在 `host:` 下生效 | `permissionGrants.ts:26-38` |
| 可授权能力 | 43 个（`grantableCapabilityIds`），其中只有 `terminal.execute` / `terminal.start` 有命令模式 | `NC:infrastructure/ai/harness/generated/toolNameIndex.json`；`permissionGrants.ts:214-239` |
| 关于 disabled | Netcatty 规则文件里**没有** `disabled` 字段（接口和清洗都没有）。黑名单有 `migrateLegacyCommandBlocklist` 规范化，但与授权文件无关 | `permissionGrants.ts:7-15,163-212`；`NC:application/state/commandBlocklistSettings.ts:10-26` |

### 2.3 Metcatty 设计

新建纯函数模块 `Sources/MetcattyCore/AI/PermissionGrantsInterop.swift`，不改动 1576 行的 `PermissionGrants.swift`：

```swift
public enum PermissionGrantsInterop {
    public enum ImportMode { case replace, merge }
    public struct ImportReport: Sendable { imported, skippedArgsPattern, skippedWildcardCapability,
        skippedFreshOnly, skippedInvalid, inactiveUnknownCapability: Int; warnings: [String] }
    /// 读取 Netcatty 或 Metcatty 的规则文件（两种形状都认）。
    public static func decode(_ data: Data) throws -> (grants: [PermissionGrant], report: ImportReport)
    /// 写出 Netcatty 可直接导入的形状（多写的字段 Netcatty 会忽略）。
    public static func encodeForExport(_ grants: [PermissionGrant]) throws -> Data
    public static func merge(existing: [PermissionGrant], incoming: [PermissionGrant]) -> [PermissionGrant]
}
```

**导入时的规范化**（Netcatty 清洗 + Metcatty 安全收口，顺序固定）

| # | 规则 | 理由 |
|---|---|---|
| 1 | 顶层必须是数组；也接受 `{ "grants": [...] }`（Metcatty 以后可能加的包装形状）。其他形状报“不是授权规则文件” | 与 Netcatty `Array.isArray` 一致 |
| 2 | 条目不是对象，或 `capabilityId` 为空：跳过，计入 `skippedInvalid` | 同 Netcatty |
| 3 | 能力是 `harness.remote_desktop.act:high-risk` 或其他 fresh-only 能力：跳过 | `permissionGrants.ts:40-51` |
| 4 | **有非空 `argsPattern` 的条目：整条跳过**，计入 `skippedArgsPattern` | Metcatty 不实现 argsPattern。如果只丢掉这个字段，条目就变成“整个能力”授权，这是**放宽**。必须跳过 |
| 5 | `capabilityId == "*"`：跳过 | Metcatty 的 `isGranted` 要求能力完全相等，留着也不会生效；同时避免以后误实现成通配 |
| 6 | `sessionPattern`：`host:<id>` 转 hostId；`host:` 后为空时跳过（与 `sanitize` 一致，不放宽）；`*` 或缺失转 nil；**其他任意字符串转 nil**（Netcatty 同样视为全局，`permissionGrants.ts:32`） | 与 Netcatty 匹配语义一致 |
| 7 | `commandPattern` 是 `/body/flags` 形状时设 `isRegex = true`，并按 `isUsablePattern` 和 512 字符上限校验；其他按 glob 处理（`isRegex = false`） | Netcatty 的 `/…/` 是 JS 正则（`permissionGrants.ts:59-96`）。Metcatty 已有 ICU 版本 |
| 8 | 命令模式只允许 `terminal.execute` / `terminal.start`。其他能力带了命令模式：跳过 | 与 `capabilitySupportsCommandPatternGrant` 一致（`permissionGrants.ts:228-230`） |
| 9 | 最后统一跑 `PermissionGrants.sanitize` | 复用现有的 `*`、`host:`、ReDoS、id、note 规则 |
| 10 | 能力不在 Metcatty 当前工具表（`CattyTools.all` + R1 的 P2 工具）中：**保留**，在表格里标灰色“当前版本不使用”，计入 `inactiveUnknownCapability` | 不会匹配任何调用，所以没有风险；保留它们，重新导出到 Netcatty 时不丢数据 |
| 11 | 去重键：`(capabilityId, hostId, commandPattern, isRegex)`。merge 模式下已有规则优先 | 现有 `saveGrants` 用的是同一个键（`AIAgentRuntime.swift:349-351`） |

**关于“disabled”的处理**（这个词在 PROGRESS 中有歧义，两种理解都处理）

- 理解 a：规则本身的 disabled 字段。Netcatty 没有。Metcatty **不新增**这个字段，以免 Netcatty 导入时把它丢掉后规则重新生效。要停用一条规则，就删掉它。
- 理解 b：用户关闭的内置 confirm 规则（`disabledBlockBuiltIns`）和用户黑名单规则。导入的命令规则如果会命中当前的 confirm 层或 hardDeny 层，运行时已经保证不放行（`AIAgentTools.swift:238` 中 `!confirmHit && isGranted`）。导入报告中**列出**这些条目（用 `CommandBlocklist.check(pattern 去掉尾部 " *")` 近似检查），表格里标“受黑名单约束，不会自动放行”。规则仍然保留。
- 高危前缀（rm、dd、chmod、kill…）的命令规则：`patterns(forCommand:)` 永远不会生成这类规则，但导入文件可能带有。处理：保留，但在报告中警告。是否在导入时直接拒绝，列为未确认项（第 11 节 #3）。倾向直接拒绝，与“始终允许”的限制一致（附录 D §6.4）。

**导出**

- 每条写 `id, capabilityId, sessionPattern ("*" | "host:<id>"), commandPattern?, createdAt, note?`，**同时**保留 Metcatty 的 `hostId`、`isRegex`。Netcatty 的清洗只复制已知字段，多出的字段会被忽略（`permissionGrants.ts:174-208`）。
- 默认文件名 `netcatty-permission-grants.json`（与 Netcatty 一致，便于互通），用 `NSSavePanel`。
- 正则规则：Metcatty 的 `isRegex = true` 规则本来就是 `/body/flags` 形状，Netcatty 能识别；flags 限 `imsx`，JS 都支持。
- **修 `PermissionGrant.encode`**：同时写 `sessionPattern`。这是 UserDefaults 的存储格式，旧数据读入时会优先读 hostId，兼容没有问题；改完后存储内容和导出文件形状一致。

**界面**（`Sources/Metcatty/App/Settings/AISettingsSecurityPage.swift`，B0 从 AISettingsTab.swift 搬出）

- 许可记忆表标题行加“导出…”和“导入…”两个按钮。
- 导入用 `NSOpenPanel`（`.json`）。解析后弹出确认框：“将导入 N 条（跳过 M 条）。替换全部现有规则 / 合并 / 取消”。默认按钮是“合并”，比 Netcatty 的“直接替换”保守（附录 F §4.6 也建议导入前确认）。下方展开报告：各类跳过的数量，以及前 5 条警告。
- 解析失败：行内红字，文案本地化（Netcatty 显示 JS 原始错误）。

### 2.4 文件

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/AI/PermissionGrantsInterop.swift`（新建） | 解析、规范化、报告、导出、合并 |
| `Sources/MetcattyCore/AI/PermissionGrants.swift` | 只改 `encode(to:)`，多写一行 `sessionPattern`（62-71） |
| `Sources/Metcatty/App/Settings/AISettingsSecurityPage.swift`（B0 搬出） | 按钮、确认框、报告 |
| `Sources/Metcatty/AI/Model/AISettingsStore+Grants.swift`（新建） | `importGrants(_:mode:)`、`exportGrantsData()` |

### 2.5 兼容

- 旧 UserDefaults 数据（没有 sessionPattern）照常解码。
- 新写出的数据多了 sessionPattern，旧版 Metcatty 解码时 hostId 优先，不受影响。
- 往返：Netcatty → Metcatty → Netcatty。除被跳过的 argsPattern / `*` 能力 / fresh-only 条目外，id、createdAt、note、sessionPattern 都不变。

### 2.6 验收

- core-checks（`PermissionGrantsInterop`）：
  1. Netcatty 样例（附录 D §2.4 的 JSON）导入后，`host:abc` 转为 hostId abc，`*` 转为 nil。
  2. 带 argsPattern 的条目被跳过。
  3. 能力为 `*` 的条目被跳过。
  4. `host:` 后为空的条目被跳过。
  5. `/^ls/i` 设 `isRegex = true`；ReDoS 正则被跳过。
  6. `sftp.write` 带命令模式的条目被跳过。
  7. 未知能力被保留并计入 inactive。
  8. 导出 JSON 每条都有 `sessionPattern`；主机规则导出为 `host:<id>`。
  9. 往返后 id、createdAt、note 不变。
  10. merge 去重。
  11. 非数组输入报错。
- ai-chat-selftest：不新增（纯数据功能）。
- GUI：导出的文件能被 Netcatty 设置页导入（需要用户在 Netcatty 上手动核对一次）；导入确认框的三个按钮；报告展开；inactive 行显示灰色。

---

## 3. 可逆假名隐私模式，以及设置页“AI 隐私 / 聊天快捷入口”

### 3.1 现状

| 项 | 现状 | 证据 |
|---|---|---|
| 不可逆打码 | `SecretRedactor`：8 条 Netcatty 规则 + mysql / sshpass。作用于工具结果、终端快照、输出读回；**不**作用于用户消息和卡片 | `Sources/MetcattyCore/AI/SecretRedactor.swift:1-60`；`AIAgentTools.swift:94-97,465` |
| 工具结果入历史 | 存的就是发给模型的内容（已打码、已截断） | `Sources/MetcattyCore/AI/AIChatModels.swift:117-121` |
| 送模型的唯一出口 | `run(for:)` 中的 `engine.complete` 闭包：`prepareRequest` → `client.complete` | `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift:362-382` |
| 其他送模型的请求 | 摘要 `summarizeHistory`、标题 `generateTitle` | `AIAgentRuntime.swift:688-707`、`:760-789` |
| 设置页 | 没有隐私设置 | `AISettingsTab.swift:9`（子页只有 providers / chat / security） |

### 3.2 Netcatty 参考

| 内容 | 证据 |
|---|---|
| 配置 `{enabled, redactPrivateIps, cidrs(≤100), patterns(≤100, RE2, 不能匹配空串)}`，存储键 `netcatty_ai_privacy_v1` | `NC:electron/mcp/externalMcpRedaction.cjs:20,39-72`；`NC:infrastructure/config/storageKeys.ts:268` |
| 占位符 `[NC_<12hex nonce>_<IP\|HOST\|SECRET>_<n>]`；同一会话里同一原值复用同一占位符 | `externalMcpRedaction.cjs:21-22,132,146-161` |
| 识别内容：密钥类键的值、PEM、Bearer、URL 密码、`key=value`、`--password`、`ghp_` / `sk-`、用户正则、公网 IP（私网 IP 需要开关或 CIDR）、host 类键的主机名 | `externalMcpRedaction.cjs:78-118,169-306` |
| 还原：`restore(value, {strict})`，严格模式下遇到未签发的占位符就抛错 | `externalMcpRedaction.cjs:421-437` |
| 映射表只在主进程；每会话 ≤10000 条 / 8 MB，最多 64 个会话；改配置后所有会话退役 | `NC:electron/shared/aiPrivacyService.cjs:16-41,49-91,118-135` |
| 中间件：发出前一次性替换 system、用户文本、reasoning、文本附件（含文件名）、工具参数、工具结果、拒绝理由；遇到未知部件直接报错；流式文本按块还原，最多暂存 256 字符的尾巴；工具参数严格还原；审批后复核策略 | `NC:infrastructure/ai/harness/modelPrivacy.ts:30-51,118-240,272-341` |
| 开启时拒绝二进制附件：`AI privacy protection cannot inspect this attachment. Use a text attachment instead.` | `modelPrivacy.ts:31,101-110,145-171` |
| fail-closed：`AI privacy protection is unavailable. No unprotected request was sent.` | `modelPrivacy.ts:30,54-95` |
| 开启后不可逆打码对该会话自动跳过 | `NC:infrastructure/ai/harness/modelSecretRedaction.ts:2-12,30,45` |
| 设置页卡片和对话框 | `NC:components/settings/tabs/ai/AIPrivacySection.tsx:11-149`；文案 `NC:application/i18n/locales/en/ai.ts:449-464`；附录 F §4.9、§5.14 |
| 聊天快捷入口开关 `netcatty_ai_show_terminal_selection_action_v1`，默认开 | `NC:components/settings/tabs/SettingsAITab.tsx:1393-1407`；`NC:application/state/useAISettingsState.ts:542-545` |

### 3.3 Metcatty 设计

**Core 纯函数**：`Sources/MetcattyCore/AI/AIPrivacy.swift`（新建）

```swift
public struct AIPrivacyConfig: Codable, Hashable, Sendable {
    public var enabled = false, redactPrivateIps = false
    public var cidrs: [String] = [], patterns: [String] = []   // 各 ≤100；正则用 NSRegularExpression + isUsablePattern
    public var epoch: String   // 每次“应用”时生成新值，见“生命周期”
}
public final class AIPrivacySession: @unchecked Sendable {   // 每个聊天一个，NSLock 保护
    public init(config: AIPrivacyConfig, nonce: String = random12Hex())
    public func protect(_ messages: [AIMessage]) throws -> [AIMessage]   // 含 system / user / assistant / tool / 附件文本
    public func protectText(_ s: String) throws -> String
    public func makeStreamRestorer() -> AIPrivacyStreamRestorer           // 保留可能是占位符前缀的尾巴，≤256
    public func restoreStrict(_ s: String) throws -> String               // 工具参数：遇到未签发的占位符抛错
    public func restoreLenient(_ s: String) -> String                     // 显示文本：未知的原样保留
    public var count: Int; public var bytes: Int                          // 上限 10000 条 / 8 MB，超出抛 limit
}
public enum AIPrivacyError: Error { case unavailable, cannotInspectAttachment, tokenUnknown, limit }
```

- 识别规则按 `externalMcpRedaction.cjs:78-306` 移植（键名白名单、公网 / 私网 IPv4 / IPv6、CIDR、主机名键）。密钥正则可以复用 `SecretRedactor` 的规则表：把规则表改成 `internal static`，并新增一个“返回匹配区间”的 API，供假名层使用，避免维护两份规则。
- 替换方式：同一原值复用同一占位符，按区间合并后一次性替换（`externalMcpRedaction.cjs:405-418` 的写法）。替换结果不再扫描，以免“占位符里又识别出 IP”。

**接入点**（唯一出口，契约）

1. `engine.complete` 闭包（`AIAgentRuntime.swift:362-382`）：B0 先把它改成调用 `AIAgentRuntime+Privacy.swift` 里的三个钩子，开始时都是空实现：
   - `let protected = try protectForModel(prepared, run:)`：开启时调用 `run.privacy.protect`；关闭时原样返回。
   - `client.complete(messages: protected, onEvent: restoringSink(sink, run:))`：对 `.textDelta` / `.reasoningDelta` 经流式还原器还原后再交给 sink。流结束时 flush 暂存的尾巴。
   - `restoreCompletion(&completion, run:)`：`message.content` 宽松还原；每个 `toolCalls[i].function.arguments` 严格还原。**严格还原失败**时，把该调用的参数换成 `{}`，并让处理器返回 `{error: "Tool arguments referenced an unknown privacy placeholder; nothing was executed."}`。实现方式：在 `ToolArguments` 解析错误路径上加一个标记，`AIAgentTools.swift:78` 已有 `parseError` 分支，可以复用。
2. `summarizeHistory`（`AIAgentRuntime.swift:688-707`）和 `generateTitle`（`:760-789`）：输入经 `protectText`，输出宽松还原。摘要文本**以原值**存入 `AIContextCompactionRecord`，下次请求时随历史一起重新替换。
3. 审批后复核：`evaluateTool` 和 `terminalExecute` 在审批等待结束后检查 `run.privacy?.config.epoch == settings.privacy.config.epoch`。不一致就拒绝执行：`AI privacy settings changed while waiting; nothing was executed.`（`modelPrivacy.ts:35-51`）。
4. fail-closed：`protect` 抛错时这一步**不发请求**，引擎得到 `AIProviderError(kind: .privacyUnavailable)`，面板错误框显示“AI 隐私保护不可用，未发送任何未受保护的请求”。附件不可检查时显示附件那条文案。

**与 SecretRedactor 的关系**

| 情况 | 行为 |
|---|---|
| 隐私关 | 维持现状：工具结果入历史前打码 |
| 隐私开 | `ToolResultFitter.fit` 的 `redact:` 参数为 false（B0 加这个参数，默认 true；`AIAgentTools.fit` 传 `redactToolResults`，计算属性定义在 +Privacy 文件中）。这样模型可以用占位符引用密钥（例如在后续命令里引用同一个 token），还原后的命令能直接执行，与 Netcatty 一致 |
| 打码过的旧结果 | 历史里已经是 `[REDACTED]`，保持不变 |
| 卡片显示 | 一直是原文（现状），不受影响 |

**映射表的生命周期**

- 位置：`AIAgentRuntime.Run.privacy: AIPrivacySession?`，只在内存，每个聊天一个。B0 在 Run 上加存储属性，类型由 B0 建桩。
- 创建：每轮开始时（`send` 中）。`settings.privacy.config.enabled` 为真且 `run.privacy` 为 nil，或其 epoch 与当前设置不同，就新建。
- 销毁：`forget(id)` / 删除聊天 / 应用退出 / 配置 epoch 变化（下一轮重建）。
- **与 Netcatty 不同、更宽松的地方**：Netcatty 改配置后旧会话直接退役，要求用户开新聊天（`aiPrivacyService.cjs:49-91`）。Metcatty 的持久化消息存的是**原值**，历史每次请求都会重新替换，所以换一个新 nonce 也能保持一致，不需要强制开新聊天。唯一的风险是**带签名的推理回放**（Anthropic thinking signature、Responses encrypted reasoning）：里面的占位符属于旧 nonce，内容又不能修改。处理：把隐私 epoch 拼进 `AIMessage.replaySource`（例如 `…|privacy:<epoch>`），epoch 变化后，现有的“只回放同源 continuation”规则（`AIClient.swift:79-81`）会自动丢弃旧推理。
- 上限：每会话 10000 条 / 8 MB。超出时 fail-closed，并提示“隐私映射已满，请开新聊天”。

**风险**

| 风险 | 影响 | 缓解 |
|---|---|---|
| 识别不全（自由文本中的密码，如 `password is hunter2`） | 泄露 | 文案明确说明“无法识别所有密钥”（`ai.privacy.description`）；支持用户正则 |
| 占位符被模型改写（拆开、改大小写、加空格） | 工具参数还原失败 | 严格还原失败时不执行，返回错误给模型；文本显示时原样保留 |
| 流式还原的切分 | 闪烁、漏还原 | 256 字符暂存尾巴，结束时 flush；还原单元测试覆盖跨块 |
| 开启后工具结果不再打码，原值写入聊天 JSON | 本地文件里有明文 | 聊天文件本来就含卡片原文。建议 `AIChatPersistence` 写文件时设权限 0600（未确认现状，第 11 节 #5） |
| 二进制附件或图片 | 无法检查 | 一律拒绝（fail-closed） |
| system prompt 中的主机名和备注 | 主机名、IP 会被替换，模型看到占位符 | 与 Netcatty 一致（整条 prompt 都替换）。`get_environment` 结果同样被替换，模型只能用 sessionId 指代主机，不影响工具调用 |
| 性能 | 每步对整段历史做一次正则替换 | 按消息 id + 内容哈希缓存已替换的结果（Run 内 LRU 256 条）；历史没变的消息不重复扫描 |

**设置页**

- 位置：`Sources/Metcatty/App/Settings/AISettingsPrivacySection.swift`（新建），嵌入“聊天”子页底部。附录 F §4.1 的建议是“聊天子页 = 聊天历史 + 快捷消息 +（P2）隐私、快捷入口”。B0 在 `AISettingsChatPage` 末尾放好 `AIPrivacySection()` 和 `AIChatShortcutsSection()` 两个调用。
- AI 隐私卡片：摘要行（“已开启 / 已关闭 · 私网 IP：开启 / 关闭 · N 个 IP 段 · M 条规则”）+“配置…”按钮，打开 sheet：
  - 开关“启用文本脱敏”；开关“脱敏私网 IP”；
  - 多行文本框“额外 IP 段（每行一个 CIDR）”；多行文本框“自定义规则（每行一个正则，不带 / 和 flags）”；
  - 说明 `ai.privacy.boundary` 改写为 Metcatty 版：“只覆盖 Metcatty 交给 Catty Agent 的上下文和工具结果”；
  - 琥珀色提示：“应用后，进行中的回合会在下一次请求时使用新的占位符”；
  - “应用”按钮。校验失败时逐行标红（CIDR 解析失败、正则无效或可能匹配空串、超过 100 条），并禁用“应用”。
- 聊天快捷入口：开关“在终端选区旁显示‘添加到 Catty Agent’”。默认开，键 `ai.chatShortcuts.selectionAction`（第 7.4 节）。

**设置键**

| 键 | 类型 | 默认 |
|---|---|---|
| `ai.privacy` | JSON `AIPrivacyConfig` | `enabled=false` |
| `ai.chatShortcuts.selectionAction` | Bool | true |

存储在 `AISettingsStore.privacy: AIPrivacySettings` 子对象中（B0 建空类，`Sources/Metcatty/AI/Model/AIPrivacySettings.swift`）。

### 3.4 文件

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/AI/AIPrivacy.swift`（新建） | 配置、会话、识别、还原、流式还原器 |
| `Sources/MetcattyCore/AI/SecretRedactor.swift` | 规则表开放成 internal，新增 `matches(in:)` 区间 API（不改现有行为） |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Privacy.swift`（B0 建桩） | 三个钩子、`redactToolResults`、epoch 复核 |
| `Sources/Metcatty/AI/Model/AIPrivacySettings.swift`（B0 建空类） | 持久化、校验 |
| `Sources/Metcatty/App/Settings/AISettingsPrivacySection.swift`（新建） | 卡片、sheet、快捷入口开关 |
| `Sources/MetcattyCore/AI/Wire/AIStreamEvent.swift` | 如需新增 `AIProviderError` 分类 `privacyUnavailable`：只加一个 case（未确认是否放在 `AIErrorClassifier` 所在的文件，B1 实施时确认） |

### 3.5 验收

- core-checks（AIPrivacy）：
  1. 同一原值复用同一占位符，不同会话的 nonce 不同。
  2. PEM、Bearer、URL 密码、`key=value`、`--password`、`ghp_` 都被替换，并且还原后与原文完全一致（往返测试）。
  3. 公网 IP 被替换；私网 IP 默认不替换，开关打开或命中 CIDR 时替换。
  4. 严格还原遇到未签发的占位符时抛错，宽松还原时原样保留。
  5. 流式还原：占位符被切在任意位置（逐字符喂入）都能正确还原。
  6. 超出上限时抛 limit。
  7. 带图片附件的消息执行 `protect` 时抛 cannotInspectAttachment。
  8. 替换结果不再被扫描（占位符内的数字不会被当成 IP）。
- ai-chat-selftest：
  - `privacyRoundTrip`：假端点 echo 模式。断言请求体里没有原始密钥和 IP，有 `[NC_` 占位符；模型回传占位符后，面板显示原值；工具参数还原后执行的命令是原值。
  - `privacyUnknownToken`：模型返回未签发的占位符，工具不执行，返回错误。
  - `privacyFailClosed`：带图片附件时请求计数为 0，并出现错误框。
  - `privacyEpochChange`：两轮之间修改配置，第二轮正常，旧的 continuation 不回放。
  
  假端点需要新增 `echo` 场景，把收到的请求体写到日志文件，供断言使用，B0 负责。
- GUI：卡片摘要；sheet 校验标红；“应用”之后下一轮生效；错误框文案。

---

## 4. 作用域：工作区、全局、`/chats`、`/rebind`、hostIds 续接

### 4.1 现状

| 项 | 现状 | 证据 |
|---|---|---|
| 作用域类型 | `AIScopeType { terminal, workspace, global }` 已定义；`AISessionScope {type, targetId, hostIds}`；`key = "<type>:<targetId>"` | `Sources/MetcattyCore/AI/AIChatModels.swift:10-24` |
| 当前面板作用域 | 有终端标签页时用 `.terminal`，targetId 是**标签页** id（包含该标签页所有窗格）；没有时用 `.global` | `AIAgentRuntime.swift:96-109` |
| 工具可见会话 | `tab(for:)` 只认 `.terminal`；global 下 `scopeSessions` 为空 | `AIAgentRuntime.swift:115-118`；`AIAgentTools.swift:25` |
| 匹配等级 | `AIScopeMatch.rank` 只实现了 terminal / global（3 / 2 / 1 / 0），**没有** workspace 成员规则 | `AIChatModels.swift:26-40` |
| 自动续接 | 只续接同类型、同 targetId 的会话（rank 3） | `Sources/Metcatty/AI/Model/AIChatStore.swift:101-105`；`AIAgentRuntime.swift:120-130` |
| 选中悬空会话 | 未运行时自动重绑到当前作用域 | `AIAgentRuntime.swift:140-150` |
| hostIds | `send` 时如果作用域相同，就刷新 hostIds | `AIAgentRuntime.swift:239-241` |
| 斜杠命令 | 只有 compact、stop、rename；保留 slug 为 compact / stop / rename / clear / help | `Sources/MetcattyCore/AI/AIQuickMessages.swift:47,88-107`；`Sources/Metcatty/AI/Composer/AIComposer.swift:34-38,163-214` |
| 标签页 id | `WorkspaceTab.id = UUID()`，**每次启动都会变**；恢复会话时会新建标签页 | `Sources/Metcatty/Terminal/Workspace.swift:46`；`Sources/Metcatty/App/AppModel+Workspace.swift:285-308` |

**关键语义差异**：Netcatty 的 terminal 是“一个终端会话”，workspace 是“一个分屏工作区”。Metcatty 现在的 `.terminal`（整个标签页的全部窗格）在语义上就是 Netcatty 的 **workspace**。

### 4.2 Netcatty 参考

| 内容 | 证据 |
|---|---|
| rank 规则（workspace 成员终端 = 3，类型不同 = 0，同 target = 3，global 且 target 不同 = 0，终端会话被其他面板占用 = 0，hostIds 有交集 = 2，否则 1） | `NC:components/ai/sessionScopeMatch.ts:3-51`；附录 E §2.2 |
| 历史排序、只续接 rank ≥ 3 | `NC:components/ai/scopedHistorySessions.ts:28-136` |
| `/chats` 列表构造、截断 42、悬空编号、`/rebind <n>` 解析与复核 | `NC:components/ai/aiChatsListing.ts:38-161`（`truncateChatTitle` 40-44、`buildAiChatsListingEntries` 53-116、`resolveRebindTargetFromArg` 122-133、`canRebindChat` 136-139、`formatAiChatsListingNote` 141-161） |
| 面板执行 `/chats` / `/rebind`（重绑前先停止该会话的回合） | `NC:components/AIChatSidePanel.tsx:576-640` |
| 识别规则：`/compact`、`/chats` 必须完全相等；`/stop`、`/rename`、`/rebind` 可以带参数；与系统命令同 slug 的快捷消息被隐藏 | `NC:infrastructure/ai/quickMessages.ts:124-130,149-181,199-224` |
| 提示条（面板命令输出，`role=status`，最高 192 px，可关闭） | `NC:components/ai/AIChatPanelContent.tsx:535-581`；附录 F §2.18 |
| global 作用域只用于插件代理（delegated） | `NC:infrastructure/ai/pluginAgent/trustedAgentRuntime.ts:167` |

### 4.3 Metcatty 设计

**类型映射**（P2 定稿）

| Metcatty | targetId | 工具可见会话 | 对应 Netcatty |
|---|---|---|---|
| `.workspace` | `WorkspaceTab.id` | 该标签页所有窗格 | workspace |
| `.terminal` | `TerminalSession.id`（单个窗格） | 只有这个窗格 | terminal |
| `.global` | nil | **无终端会话**；vault、片段、端口转发等不依赖会话的工具照常可用 | global（Netcatty 侧边栏不用） |

**面板切换**

- 顶栏标题旁加一个分段小控件“标签页 / 窗格”（只在当前标签页有 2 个及以上窗格时显示），默认“标签页”，与现有行为一致。
- 存储键 `ai.panelScopeMode`（`"workspace"` / `"terminal"`），放在 `AIChatStore` 中（属于界面状态，不放 AISettingsStore）。
- 窗格模式下，目标窗格是 `tab.focusedSession`。焦点切换会改变作用域 key，面板随之切换会话（每个作用域有自己的草稿和视图，`AIChatStore.panelViews`）。

**旧数据迁移**

- `AISessionScope` 加可选字段 `schema: Int?`。阶段 ≤5 写出的数据没有这个字段，`type == .terminal` 表示“整个标签页”，解码时转成 `.workspace`（targetId 不变）。新写出的数据带 `schema = 2`。
- 因为标签页 id 每次启动都会变，旧会话升级后本来就都是悬空的，迁移只影响显示的类型和 rank，不会丢会话。

**rank 补全**（`AIScopeMatch.rank` 加参数 `workspaceMembers: Set<String>`，值为当前标签页内各窗格的会话 id）

| 条件（按顺序） | rank |
|---|---|
| 面板是 workspace，会话是 terminal，且其 targetId 属于 `workspaceMembers` | 3 |
| 类型不同 | 0 |
| targetId 相同 | 3 |
| 面板是 global | 0 |
| 面板是 terminal，会话所在窗格仍然存在 | 0 |
| 双方都有 hostIds：有交集为 2，无交集为 0 | 2 / 0 |
| 其他 | 1 |

“终端会话被其他面板占用”这一条在 Metcatty 里简化为“目标仍然存在”（Metcatty 只有一个 AI 面板）。

**全局作用域**（没有终端标签页时）

- `panelScope()` 返回 `.global`（现状）。补充：
  - system prompt 的 `scopeType: .global`、`scopeLabel: "Global"`、`hosts: []`（`AIAgentTools.swift:64-71` 目前固定写 `.terminal`）；
  - `get_environment` 返回 `No hosts are available in the current scope.`（现有分支）；
  - 需要会话的工具返回现有的“不在作用域内”错误；
  - 空状态文案：“当前没有打开的终端，Catty Agent 只能使用 Vault、片段等不依赖会话的工具”。
- 用户打开第一个终端标签页后，作用域 key 变化，面板切到新标签页的草稿；global 会话留在历史里（rank 0，只在 global 面板可见，`/chats` 会列出）。

**`/chats` 与 `/rebind`**

- Core（`AIQuickMessages.swift`）：
  - `AISlashCommand` 加 `.chats`、`.rebind(String)`；`/chats` 必须完全相等，`/rebind` 后面可以带参数（`quickMessages.ts:199-224`）。
  - **不把** `chats` / `rebind` 加进 `reservedSlugs`：`sanitize` 会删除已有的同名快捷消息（`AIQuickMessages.swift:47-63`），会丢用户数据。改为新增 `systemCommandSlugs`：只在选择器里隐藏同名快捷消息（`quickMessages.ts:149-181`）；新建快捷消息时，编辑器校验拒绝这些 slug。
  - 新建 `AIChatsListing`（纯函数，移植 `aiChatsListing.ts:38-161`）：输入为按 rank 排好的行、当前会话 id、存活目标集合、标签页标题映射、相对时间格式化函数；输出条目和文本。文本格式与 Netcatty 一致：首行 header，每行 `` `${marker} ${title} — Catty Agent · ${scopeLabel} · ${relativeTime}${rebindHint}` ``，悬空条目带编号，最后附 rebind 提示。
- 执行：
  - B0 把 `AIComposer.execute` 改成委托 `app.ai.perform(command, scope:, session:, draft:)`，实现在 `AIAgentRuntime+Slash.swift`。
  - `/chats`：在面板提示条显示列表，不发给模型。
  - `/rebind n`：取最近一次 `/chats` 结果中第 n 个悬空条目，用 `canRebindChat` 复核 → 如果该会话正在运行，先 `await stop` → 改 scope 并 `markChanged` → 当前作用域视图切到该会话。无效编号时在提示条显示用法。
- 选择器系统命令表：B0 把 `AIComposer.swift:34-38` 的硬编码数组移到 Core `AISlashCommand.systemEntries`（slug、标题键、副标题键、图标），B2 在 Core 中追加两项，不碰 AIComposer。

**提示条**（附录 F §2.18，P2）

- `AIChatStore.panelNotes[scopeKey]: AIPanelNote?`（text、kind）。在输入框上方显示：最高 192 pt，可滚动，有 ✕，`accessibilityAddTraits(.updatesFrequently)` 并播报。
- 同一时刻只显示一条。优先级：面板命令输出 > 配置提示（现有的 setupBanner，`AIAgentPanel.swift:80-97`）。

**hostIds 续接**

- 现有逻辑保留：发送时刷新 hostIds；rank 2 的会话在历史和“最近”列表里靠前（`historyRows` 已按 rank 排序）。
- 补充：
  1. 窗格增减时（`tab.sessions` 变化）也刷新当前会话的 hostIds，不只在发送时刷新。
  2. 打开作用域时没有 rank 3 会话、但有 rank 2 会话：空状态顶部显示“继续与 <主机> 的上次对话”按钮，点击走 `select`（会重绑）。**不**自动续接，与 Netcatty“只续接 rank ≥ 3”一致。
  3. 可选：会话恢复时沿用原来的标签页 id，使 rank 3 续接能跨重启生效。需要给 `WorkspaceTab` 加 `init(id:)`，涉及非 AI 文件，列为未确认项（第 11 节 #6）。

### 4.4 文件

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/AI/AIChatScope.swift`（B0 从 AIChatModels.swift 搬出 8-40 行） | schema 迁移、workspace rank |
| `Sources/MetcattyCore/AI/AIChatsListing.swift`（新建） | `/chats` 列表、`/rebind` 解析 |
| `Sources/MetcattyCore/AI/AIQuickMessages.swift` | `.chats` / `.rebind`、`systemCommandSlugs`、`systemEntries` |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Scope.swift`（B0 搬出 93-150 行） | panelScope 三种模式、`scopeDescriptor(for:)`（供 prompt 使用）、open / select |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Slash.swift`（B0 建桩） | `perform(_:)` |
| `Sources/Metcatty/AI/AIAgentTools.swift` | `scopeSessions` 支持三种类型（B0 改成调用 +Scope 中的 `sessions(for:)`） |
| `Sources/Metcatty/AI/Model/AIChatStore.swift` | `panelScopeMode`、`panelNotes`、`historyRows` 传入 members |
| `Sources/Metcatty/AI/Panel/AIPanelViews.swift` | 顶栏切换控件、提示条视图 |
| `Sources/Metcatty/AI/AIAgentPanel.swift` | 嵌入提示条、空状态的续接按钮 |

### 4.5 验收

- core-checks：
  1. 旧 JSON（`type: terminal`、没有 schema）解码为 workspace。
  2. rank 表全部 7 条（含 workspace 成员规则）。
  3. `AISlashCommand.parse`：`/chats` 正确识别，`/chats x` 返回 nil；`/rebind 2` 正确识别。
  4. `AIChatsListing` 文本与 Netcatty 测试样例 `NC:components/ai/aiChatsListing.test.ts` 的期望一致：标题截断到 42、悬空条目编号、`•` 标记、rebind 提示。
  5. `resolveRebind`：非数字、0、越界都返回 nil。
  6. 名为 `chats` 的快捷消息在 sanitize 后仍然保留，但被 `filterForPicker` 隐藏。
- ai-chat-selftest：
  - `globalScopeNoSessions`：没有标签页时 `get_environment` 返回 0 台主机，`terminal_execute` 返回作用域错误。
  - `rebindStopsRunning`：运行中执行 `/rebind`，先停止再重绑，停止期间不写文件。
  - `paneScopeIsolation`：窗格模式下只能访问焦点窗格（需要 selftest 构造两个窗格，可以使用本地会话桩）。
- GUI：标签页 / 窗格切换；`/chats` 提示条的滚动和关闭；`/rebind` 后面板切换；没有终端时的空状态；关闭标签页后会话出现在 `/chats` 的悬空项中。

---

## 5. 上下文管理 P2

### 5.1 现状

| 项 | 现状 | 证据 |
|---|---|---|
| 估算 / 阈值 / prewarm | 已实现 `AIContextThresholds.compute`（含 prewarm） | `Sources/MetcattyCore/AI/AIContextBudget.swift:105-135,223-227` |
| 请求前准备 | 超长用户输入转存 → 超过阈值时对“本轮之前的稳定前缀”做 LLM 摘要（缓存 + FNV 校验，只用于本次请求） | `AIAgentRuntime.swift:603-685` |
| 摘要失败 | **原样返回**（没有退回最近 10 条，也没有附归档提示） | `AIAgentRuntime.swift:666-673` |
| `/compact` | 持久化 `AIContextCompactionRecord` | `AIAgentRuntime.swift:709-756` |
| 413 | 只做 `emergencyCompress` 后重试一次，每**步**一次 | `AIAgentRuntime.swift:374-381` |
| 去重 | `ToolResultDedup` 只做只读去重，没有写操作回放 | `Sources/MetcattyCore/AI/ToolResultFitting.swift:400-423` |
| 输出仓库 | `ToolOutputStore`（4 M/句柄，30 分钟 TTL，每聊天 64 个句柄） | `ToolResultFitting.swift:155-183` |
| 引擎 | 每一步调一次 `engine.complete`，所以 `prepareRequest` 本身就是“步骤级”的 | `AIAgentRuntime.swift:362-366` |

### 5.2 Netcatty 参考

| 能力 | 证据 |
|---|---|
| 过期裁剪四条规则、读取键、只读工具判定 | `NC:infrastructure/ai/harness/staleContextPruner.ts:244-290`（只读判定 244-253、读取指纹 255-285）、`398-442`；附录 E §4.6 |
| 轮前流水线、重注入消息 | `NC:infrastructure/ai/harness/contextManager.ts:113-136,189-322` |
| 步骤预算守卫、句柄提示 | `contextManager.ts:354-415,417-546,457-494`；`NC:infrastructure/ai/harness/compactionPruner.ts:57-79` |
| 两阶段预热与消费 | `NC:infrastructure/ai/harness/twoPassCompaction.ts:31,46-113`；`NC:infrastructure/ai/harness/cattyRuntime.ts:95-157` |
| 摘要输入裁剪 | `cattyRuntime.ts:133-146`；`compactionPruner.ts:92-107` |
| 归档与产物 | `NC:infrastructure/ai/harness/compactionArtifacts.ts:3-37`；`cattyRuntime.ts:158-201`（提示原文见附录 E §4.9 ②） |
| 摘要失败的退路 | `cattyRuntime.ts:61-68,238-271` |
| SessionState | `NC:infrastructure/ai/harness/sessionState.ts:21-32,101-125,276-312`；更新时机 `NC:infrastructure/ai/harness/agentRuntime.ts:143-229`；清理 `agentRuntime.ts:86-94` |
| 413 重试（工具进展、新建 assistant、写回放） | `NC:infrastructure/ai/cattyRequestTooLargeRetry.ts:29-80`；`NC:infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:618-670`；`NC:infrastructure/ai/harness/toolResultDedup.ts:51-63` |
| 类型压缩、413 紧急截断 | `NC:infrastructure/ai/requestPayloadCompression.ts:4-9,138-300` |

### 5.3 Metcatty 设计

#### 5.3.1 流水线（每一步调用 `prepareRequest`，顺序固定）

```text
0  超长用户输入转存（现状）
1  完整性修复（引擎已有 AIToolHistory.repair，不重复）
2  估算 → underPressure = estimate ≥ threshold（或 force / 413）
3  过期裁剪 StaleToolPruner（始终：工具调用参数脱敏；仅在压力下：四条规则）
4  类型压缩：tool 结果 > max + max(2048, max/2) 时头尾截断（默认 36 000 字符）
5  LLM 摘要（现有自动摘要；消费两阶段缓存；摘要前归档）
   └ 失败：保留最近 10 条 + 失败提示（含归档句柄）
6  重注入：发生过调整，并且（有压力或做过摘要）时，在最前面插入 SessionState 消息
7  步骤预算守卫：仍然超阈值时 → 头部紧急压缩 → 只保留最近 10 条 → 从头部成对删除（至少留 2 条）
8  被裁掉的句柄：在尾部追加 [Tool output handles available: id1, id2]
9  预热：prewarm ≤ estimate < threshold，并且不是 force / 413 时，在后台启动第一阶段笔记
```

#### 5.3.2 过期裁剪四条规则（新建 `Sources/MetcattyCore/AI/AIStaleContextPruner.swift`，纯函数）

- 输入：`[AIMessage]`、`underPressure`。通过前面 assistant 消息的 `toolCalls` 建立 `toolCallId → (name, argsJSON)` 映射。
- 始终执行：历史中 tool 调用的参数用 `SecretRedactor` 打码。隐私开启时跳过，交给假名层处理。

| 规则 | 读取键 / 条件 | 替换文本（原样照抄） |
|---|---|---|
| R1 同一读取键只保留最新一次 | `terminal_poll` 用 jobId + offset；`terminal_read_context` 用 sessionId + range + startLine + maxLines；`sftp_read_file` 用 sessionId + path；`read_attachment` 用 attachmentId / filename（`staleContextPruner.ts:255-285`） | `[superseded read: <key>]` |
| R2 每个终端会话的 terminal_execute 只保留最后 2 次 | sessionId | `[earlier terminal output omitted: command=<脱敏命令>]` |
| R3 之后已有 >10 个 user 轮次，并且工具是只读类 | 名称按 `[._-]` 切分：包含 read / get / list / search / fetch / inspect / status / info / poll，且不包含写类词（`staleContextPruner.ts:244-253`） | `[older tool result omitted: tool=<name>, chars=<n>]` |
| R4 之后已有 ≥3 个 user 轮次，并且结果 >4000 字符 | — | 头 1500 + `\n\n[... tool result shortened: N chars omitted ...]\n\n` + 尾 1500 |

- 错误结果（`isErrorResult`）和已经是占位文本的结果不动。
- 被替换的结果如果包含 `handleId=tool-output-…`，收集起来供第 8 步使用。

#### 5.3.3 步骤预算守卫（同一个文件，`AIStepBudgetGuard.apply(messages, threshold, estimate:)`）

- 只对尾部 10 条以外的头部做 `AIContextCompaction.emergencyCompress`（tool 4000 / 非 user 8000，跳过 system）。
- 仍然超阈值：只保留 system + 最近 10 条（用现有的 `safeSplitIndex` 保证不切断工具对）。
- 仍然超阈值：从头部开始删除，删除时 tool 调用和结果成对删，至少留 2 条。
- 句柄提示放在**尾部**，作为一条 user 文本。注意 Anthropic 要求 user / assistant 交替：AnthropicCodec 已经会合并连续的 user 块（`Sources/MetcattyCore/AI/Wire/AnthropicCodec.swift:185-203`），实施时要加断言覆盖。

#### 5.3.4 SessionStateStore 重注入（新建 `Sources/MetcattyCore/AI/AISessionState.swift`）

- 结构照 `sessionState.ts:21-32`：userGoal（≤500）、decisions（≤15）、activeHosts、activeJobs、terminalReadCursors、editedFiles、planItems、blockers（≤10）、updatedAt。
- 存放位置：`AIAgentRuntime.Run.context.sessionState`。只在内存，随 Run 一起生命周期，所以不需要 LRU 64。B0 在 Run 上加 `let context = AIRunContextState()`，类定义在 `Sources/Metcatty/AI/Runtime/AIRunContextState.swift`，归 B2。
- 更新时机：

| 时机 | 内容 |
|---|---|
| `send()` | `mergeFromUserGoal(text)` |
| `mirror(.assistant)` | 决策句式：`/\bdecided to\b[:\s]+(.{10,200})/i`、`/\bwill use\b…/`、`/\bconstraint[:\s]+…/`（`sessionState.ts:109-125`） |
| `mirror(.tool)` | `terminal_execute` 写 `activeHosts[sessionId].lastCommand`（打码后）；`terminal_start` / `poll` / `stop` 写 `activeJobs`；`terminal_read_context` 写游标；SFTP 写类工具写 `editedFiles`；错误结果写 blockers |

- `toReinjectionText()` 逐行输出，格式照附录 E §2.4。重注入消息照附录 E §4.9 ④ 原文，只把首行改成 `[Metcatty session context — preserved after compaction]`。
- `Permission mode:` 一行使用第 1 节的生效模式（作用域不一致时写全局 + overrides 简述）。

#### 5.3.5 两阶段预热（`Run.context.prewarm`）

- 条件：`prewarm ≤ estimate < threshold`，并且不是 force / 413。
- 保护尾 `max(10, ceil(消息数 × 5%))`，按安全切点取前缀，对前缀格式化后算 FNV 指纹。
- 同一模型、同一指纹已有缓存或进行中的任务时跳过。否则启动后台 Task，用附录 E §4.9 ② 第一段提示原文请求第一阶段笔记，结果截到 12 000 字符，失败存空串。
- 消费：`summarizeHistory` 开始时，如果缓存的模型一致、前缀指纹与当前前缀一致，就 await 笔记，输入改为 `[FIRST-PASS NOTE FOR N EARLIER MESSAGES]\n<笔记>\n\n[REMAINING EXACT MESSAGES]\n<剩余>`；不一致就丢弃。
- stop / forget / undo / `/compact` 时取消并清空缓存。现有的 `autoCompactSummary` 缓存保留，它们是两层缓存：笔记是“半成品”，summary 是“成品”。

#### 5.3.6 归档 handle 与 `tool_output_read`

- 摘要前：把**未经裁剪**的原始前缀用 `formatMessagesForCompaction` 格式化，存入 `outputStore`（capabilityId `conversation.archive`）；超过 `maxHandleChars` 时截断，并记录 `sourceTruncated`。
- 摘要后：产物存为 `compaction.artifact`（包含 trigger、model、archiveHandleId、输入、输出）。
- 摘要文本末尾附归档提示（附录 E §4.9 ② 原文：`[Exact conversation snapshot archived locally: handleId=… Use tool_output_read search/range only when the summary lacks a needed exact detail.]`；截断时开头换成 `Bounded conversation snapshot (source exceeded the local archive cap)`）。
- **`/compact` 持久化的摘要不写入句柄提示**：句柄只在内存保存 30 分钟，写进持久化记录会变成死链。改为请求时检查：如果 `run.context.lastArchiveHandle` 仍然存在，就在摘要对后面临时追加提示。
- 摘要失败的退路：保留最近 10 条，并在重注入消息中加 `Compaction summary failed. Earlier exact|bounded conversation remains available at tool output handle <id>; search/read it before guessing missing details.`（`cattyRuntime.ts:61-68`）。
- `tool_output_read` 不需要改：现有的 `mode` / `query` / `offset` 已经支持 search 和 range（`AIAgentTools.swift:181-187`）。

#### 5.3.7 413 重试

Metcatty 每一步单独请求，所以“工具进展”对应的是**本轮之前几步已经写入历史的 assistant / tool 消息**。这些消息已经各自独立，失败的只是当前这一步。对照 Netcatty：

| Netcatty 做法 | Metcatty 对应 |
|---|---|
| 每**轮**最多重试一次 | 加 `Run.context.did413RetryThisTurn`，在 `send()` 中清零。现状是每步各一次，需要收紧 |
| 有工具进展就新建 assistant 消息，否则清空当前 assistant | 413 发生在流开始之前（HTTP 状态码），当前步还没有创建流式占位，**不需要**新建或清空。为保险起见，重试前调用 `discardEmptyPlaceholder`（`AIAgentRuntime.swift:543-551`），万一某些网关先返回 200 再在流中报 413，也能处理 |
| 强制压缩（force + `413-retry` + 4000 / 8000 + 附件换占位）后重试 | 重试时用 `prepareRequest(force: true, reason: .retry413)` 走完整流水线（裁剪 → 摘要 → 守卫），再 `emergencyCompress`，并把 `AIMessage.attachments` 换成占位文本（第 7.3 节）。替代现在“只做紧急截断” |
| 写操作回放保护（`toolResultDedup.ts:51-63`） | `ToolResultDedup` 增加：`recordWrite(fingerprint:result:)`、`enableWriteReplay()`、`replayWrite(fingerprint:) -> String?`（每个指纹只消费一次）。写工具执行成功后记录 `tool + 规范化参数` 的指纹；本轮发生过 413 重试，并且之前有写工具完成时，开启回放。模型再次发出完全相同的写操作时，不执行，返回 `{"replayed": true, "note": "This write already ran earlier in this turn; it was not executed again.", "result": <原结果>}`。接入点在 `evaluateTool` 和 `terminalExecute` 的最前面（只对 `policy.write` 生效） |

### 5.4 文件

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/AI/AIStaleContextPruner.swift`（新建） | 四条规则 + 预算守卫 + 句柄收集 |
| `Sources/MetcattyCore/AI/AISessionState.swift`（新建） | 状态、更新、重注入文本 |
| `Sources/MetcattyCore/AI/AIContextBudget.swift` | 类型压缩阈值函数、`formatMessagesForCompaction` 的附件占位、两阶段输入拼接、重注入消息构造、图片视觉 token（每张 1200 / 600，附录 E §4.2） |
| `Sources/MetcattyCore/AI/ToolResultFitting.swift` | `ToolResultDedup` 写回放 |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Context.swift`（B0 搬出 589-756 行） | 流水线、预热、归档、失败退路、413 |
| `Sources/Metcatty/AI/Runtime/AIRunContextState.swift`（B0 建空类） | sessionState、prewarm、did413、lastArchiveHandle |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift` | `mirror` / `send` 调用 sessionState 更新（B0 预留钩子 `contextDidAppend(_:)`）；413 分支改为调用 `retryAfter413` |

### 5.5 兼容

- 不改持久化格式：自动压缩结果仍然不写回，与 Netcatty 一致（附录 E §4.4）；`/compact` 的记录格式不变。
- SessionState 和归档都只在内存，重启后不存在，与 Netcatty 一致（Netcatty 的 SessionStateStore 也只在内存）。

### 5.6 验收

- core-checks：
  1. 四条规则各一组正反例（错误结果不动、占位不重复替换、R3 的“写类词”排除、R4 的头尾长度）。
  2. 只读工具名判定：`sftp_read_file` 为真，`snippets_run` 为假，`tool_output_read` 为真。
  3. 预算守卫三档依次生效，不切断工具对，至少留 2 条。
  4. 句柄提示追加在尾部。
  5. SessionState 重注入文本格式（空项省略，最近 5 / 20 / 3 条的截取）。
  6. 两阶段输入拼接格式；指纹不一致时退回全量。
  7. 归档提示原文（含截断版）。
  8. 写回放：相同指纹只回放一次，不同参数不回放，未开启时不回放。
  9. 413 重试计数按轮计算。
  10. Anthropic 编码：尾部追加的 user 提示与 tool_result 合并成一个 user 消息。
- ai-chat-selftest：
  - `stalePruneUnderPressure`：用小上下文窗口（如 4000）的假提供商跑多轮读取，断言第 N 轮请求体中出现 `[superseded read:` 和 `[earlier terminal output omitted:`。
  - `summaryFailFallback`：摘要请求返回 500，断言请求里只保留最近 10 条，并包含 `Compaction summary failed`。
  - `retry413Once`：假端点 `toolarge413` 场景（第一次返回 413，之后正常），断言一轮只重试一次，第二次请求经过了裁剪。
  - `writeReplayAfter413`：413 之后模型重发同一条写命令，断言没有执行第二次（PTY 桩计数为 1）。
  - `prewarmUsed`：估算落在 prewarm 区间时出现一次后台请求；越过阈值后摘要请求包含 `[FIRST-PASS NOTE`。
  
  假端点新增 `toolarge413` 和按请求序号返回的脚本化场景，由 B0 统一添加。
- GUI：长会话（填满窗口）下面板没有卡顿；“正在压缩上下文”状态（如果做）；在压缩中执行 `/stop`。

---

## 6. 网络搜索设置页

`web_search` / `url_fetch` 的工具 schema 和处理器归 R1（`part-tools.md` 批次 C：`WebSearch.swift` 等）。这里只负责设置页和设置键。

### 6.1 现状

没有任何网络搜索设置。设置页的子页只有 providers / chat / security（`AISettingsTab.swift:9-29`）。`CattyPromptContext` 已有 `webSearchEnabled` 字段（`Sources/MetcattyCore/AI/CattySystemPrompt.swift:46`）。

### 6.2 Netcatty 参考

| 内容 | 证据 |
|---|---|
| 一张卡片，改动立即保存：启用开关、提供商下拉（tavily / exa / bocha / deepseek / zhipu / searxng，切换时清空 Key 并把 apiHost 设为预设）、API Key（失焦时加密保存，清空即删除，SearXNG 隐藏）、API 地址（SearXNG 必填）、最大结果数（1–20，默认 5） | `NC:components/settings/tabs/ai/WebSearchSettings.tsx:43-213`；附录 F §4.3 |
| 预设与 `isWebSearchReady` | `NC:infrastructure/ai/types.ts:405-435` |
| 存储 `netcatty_ai_web_search_v1`（整个对象，为 null 时删除键） | `NC:application/state/useAISettingsState.ts:319-325`；`NC:infrastructure/config/storageKeys.ts:243` |
| 文案 | 附录 F §5.11 |

### 6.3 Metcatty 设计（契约：看板 #3，R1 在 #4 确认）

**类型**（B0 建好，之后归 B3）：`Sources/MetcattyCore/AI/WebSearchConfig.swift`

```swift
public enum WebSearchProviderId: String, Codable, CaseIterable, Sendable { case tavily, exa, bocha, deepseek, zhipu, searxng }
public struct WebSearchPreset: Sendable { public let name: String; public let defaultApiHost: String; public let requiresApiKey: Bool }
public struct WebSearchConfig: Codable, Hashable, Sendable {
    public var providerId: WebSearchProviderId = .tavily
    public var apiHost: String?        // nil/空 = 预设
    public var enabled = false
    public var maxResults: Int?        // 1...20，nil = 5
    public static func isReady(_ c: WebSearchConfig?, hasKey: Bool) -> Bool   // 照 types.ts:425-435
    public var effectiveApiHost: String; public var effectiveMaxResults: Int
}
```

**设置键**

| 键 | 存储 | 说明 |
|---|---|---|
| `ai.webSearch` | UserDefaults，`WebSearchConfig` 的 JSON；为 nil 时删除键 | 与 Netcatty 的“整个对象”一致 |
| `ai.webSearch.<providerId>.apiKey` | 钥匙串，`SecretKey.webSearchKey(providerId: String)` | 按提供商分别存。**有意偏离** Netcatty“切换即清空”：切回原提供商时 Key 还在。SearXNG 不存 Key |

**运行时读取接口**（只读，R1 使用）

```swift
app.aiSettings.webSearch.config: WebSearchConfig?
app.aiSettings.webSearch.hasKey(_ id: WebSearchProviderId) -> Bool   // 可观察的缓存字典，不在视图里读钥匙串（D-14）
app.aiSettings.webSearch.apiKey(for:) -> String?                      // 只在工具执行时读
app.aiSettings.webSearch.isReady: Bool
```

**R1 请求的 3 处改动**（看板 #4）：

- `AIAgentRuntime.swift:288`（makeClient 的 tools）、`:600`（用量环）、`:623`（prepareRequest 估算）改用 `CattyTools.available(webSearchReady: app.aiSettings.webSearch.isReady)`，`CattyTools.available` 由 B0 提供。
- `CattyPromptContext.webSearchEnabled` 传同一个值（在 `AIAgentRuntime+Prompt.swift` 中，B1）。

这 3 处都由 **B0** 一次改完，避免 B2 和 B1 抢同一个文件。

**设置页**：新建子页 `Sources/Metcatty/App/Settings/AISettingsWebSearchPage.swift`。B0 在 `AISettingsTab.Page` 中加 `.webSearch`，并加上 tag 和 switch 分支。

| 控件 | SwiftUI | 规则 |
|---|---|---|
| 启用网络搜索 | `Toggle` | 立即保存 |
| 搜索服务 | `Picker(.menu)` | 切换时：apiHost 设为 nil（用新预设），Key 状态按新提供商刷新 |
| API Key | `SecureField` + 👁 切换 + “删除 Key” | 失焦（`@FocusState`）或 `.onSubmit` 时保存；空字符串表示删除；SearXNG 时隐藏；已配置时占位符显示“已保存” |
| API 地址 | `TextField` | 输入时保存（去抖 400 ms）；占位符显示预设地址；SearXNG 下的说明用 `apiHost.searxngDescription`；URL 非法时红字提示（`isReady` 为 false） |
| 最大结果数 | `TextField(value:format:)` + `Stepper` | 1–20 钳制 |
| 状态行 | `Text` | 根据 `isReady` 显示“可用：模型可以使用 web_search”或缺少的项（未启用 / 缺 Key / 缺地址 / 地址非法） |

文案：附录 F §5.11 的 zh-CN 原文，写入 zh-Hans 的 B3 段。

### 6.4 验收

- core-checks：
  1. `isReady` 真值表：未启用、缺 Key（tavily）、SearXNG 无地址、SearXNG 地址非法、SearXNG 合法且无 Key 为真。
  2. `WebSearchConfig` 解码时，未知 providerId 回退到 tavily，maxResults 钳制。
  3. `SecretKey.webSearchKey("exa").account == "ai.webSearch.exa.apiKey"`。
  4. `CattyTools.available(webSearchReady: false)` 不含 `web_search`（这条断言可以由 R1 写在 part-tools 中，二选一，以免重复）。
- ai-chat-selftest：`webSearchToolGating`：设置未就绪时请求体的 tools 中没有 web_search，就绪后有（使用内存设置，不写真实 UserDefaults 和钥匙串）。
- GUI：切换提供商时 Key 状态变化；SearXNG 隐藏 Key 输入；失焦保存；状态行。

---

## 7. 界面细节

### 7.1 代码块语法高亮（不引入新依赖）

- 现状：`CodeBlockView` 是纯等宽文本，带“复制”和 shell 语言的“键入到终端”按钮（`Sources/Metcatty/AI/Markdown/MarkdownView.swift:75-135`）。块解析在 `Sources/MetcattyCore/AI/MarkdownBlocks.swift`，流式时会冻结前缀。
- Netcatty：Shiki 懒加载，只有正文含代码围栏时才加载，输入框空闲时再加载（`NC:components/ai-elements/messageResponse.tsx:38-60`；`NC:components/ai/aiMarkdownWarmup.ts:5-11,153-170`；附录 F §3.3）。
- 设计：
  - Core 新建 `Sources/MetcattyCore/AI/CodeHighlighter.swift`：基于正则的小词法器，输出 `[(Range<String.Index>, TokenKind)]`，`TokenKind ∈ {keyword, string, comment, number, type, function, variable, operator, meta, deleted, inserted}`。
  - 语言族：shell（bash / sh / zsh / console / fish）、json、yaml、toml / ini / conf / nginx、python、javascript / typescript、go、rust、swift、sql、diff、dockerfile、xml / html；别名表放在同一个文件。未知语言不高亮。
  - 渲染：`CodeBlockView` 用 `AttributedString` 上色，颜色用系统语义色（`.systemPink` / `.systemGreen` / `.secondaryLabelColor` 等），自动适配深色模式。
  - 时机：只对**已冻结**的块（流式结束或位于冻结前缀中）高亮；流式中的最后一块显示纯文本（附录 F §3.4 第 4 条）。在 `Task.detached` 中计算，结果按 `hash(code + lang)` 缓存（LRU 256）。超过 20 000 字符或 1 000 行时不高亮。
  - `console` 语言：以 `$ ` / `# ` 开头的行高亮为命令，其余行按输出处理。
- 验收：
  - core-checks：每个语言族各 1 条样例的 token 序列；字符串内的 `#` 不算注释；未闭合的字符串不越界；20 000 字符的上限生效。
  - GUI：深色和浅色主题下的颜色；流式结束后才上色；选区复制得到纯文本。

### 7.2 跳转导航

- 现状：`AIMessageList` 已有底部锚点、“加载更早”和 ↓ 按钮（`Sources/Metcatty/AI/Messages/AIMessageViews.swift:11-89`），没有跳转。
- Netcatty：右上角 28 px 按钮，用户消息 ≥3 条时显示；列表项为“序号 + 前 36 字”，空消息显示 `ai.chat.jumpUntitled`；选择后停止跟随、扩大窗口、`scrollIntoView(start)`；流式期间目标保持固定，直到用户回到底部或点 ↓（`NC:domain/chatJumpNav.ts:5-55`；`NC:components/ai/ChatJumpNav.tsx:28-147`；`NC:components/ai/ChatMessageList.tsx:428-456`）。
- 设计：
  - Core `AIChatJumpNav.entries(messages) -> [(id, index, label)]`，移植 chatJumpNav.ts，36 字按字素截断。
  - `AIMessageList` 的 overlay(topTrailing) 加按钮和 Popover 列表。选择时：`pinned = false`，`window = max(window, visible.count - targetIndex)`，下一个 runloop 执行 `proxy.scrollTo(id, anchor: .top)`，设 `jumpPinnedId`。`followKey` 变化时，如果 `jumpPinnedId != nil` 就不滚到底。点 ↓ 或滚回底部时清除。
  - 无障碍：按钮 `.help("跳转到消息")`，列表项可用键盘选择。
- 验收：
  - core-checks：条目数、截断、空消息标签。
  - GUI：少于 3 条用户消息时不显示；跳转到被“加载更早”隐藏的消息；流式期间跳转后不被拉回底部。

### 7.3 附件 UI 与三种协议的发送字段

数据模型契约见第 10 节（`AIChatAttachment`、`AIWireAttachment`）；工具 `list_attachments` / `read_attachment` 归 R1。

| 项 | 设计 | Netcatty 证据 |
|---|---|---|
| 入口 | 输入框左下角“+”菜单：文件… / 图片…（`NSOpenPanel` 多选，图片限 `UTType.image`）/ 斜杠命令。不做 @ 主机和笔记 | `NC:components/ai/ChatInput.tsx:1355-1365,1625-1720` |
| 拖入 | 在 `AIComposer` 上 `.onDrop(of: [.fileURL, .image])`；拖入时高亮边框 | `ChatInput.tsx:1000-1019` |
| 粘贴 | `ComposerTextView`（NSTextView 子类）重写 `paste(_:)`：剪贴板有 fileURL 时加为附件；有图片数据（png / tiff）时写成临时 png 再加为附件；有纯文本时走原有逻辑 | 同上 |
| 存储 | 添加时复制到 `~/Library/Application Support/Metcatty/AIChats/attachments/<chatId>/<id>-<filename>`（R1 提议，已采纳）。草稿阶段还没有 chatId，先放 `attachments/draft-<scopeKey 哈希>/`，发送时移动 | — |
| 上限 | 单个 20 MiB，超出提示“附件过大（上限 20 MB）” | `NC:application/state/useFileUpload.ts:16`；`NC:components/AIChatSidePanel.tsx:882-892` |
| 芯片 | 输入框上方横向排列：图片显示 32 pt 缩略图，其他显示文件图标；文件名、大小、✕；终端选区显示“终端选区 · N 行” | `ChatInput.tsx:1320-1340` |
| 预览 | 点击芯片：文件用 QuickLook（`QLPreviewPanel`）；终端选区用 Popover 显示前 32 KB 文本 | — |
| 视觉警告 | 带图片、且当前模型被判定为不支持视觉时，显示琥珀条“当前模型可能不支持图片”+“切换模型”。判定方法：模型发现的元数据有 vision 标记时用它；否则不提示（未确认，第 11 节 #8） | `ChatInput.tsx:1223-1243` |
| 发送条件 | 有文字**或**有附件 | `NC:components/AIChatSidePanel.tsx:1757-1772` |
| 用户气泡 | 文字下方显示附件芯片（只读，点击预览）；文件已删除时显示“附件已不存在” | — |
| 删除聊天 | `AIChatStore.remove` 后删除 `attachments/<chatId>/`（B0 在 `forget` 中预留 `cleanupAttachments(id)` 钩子） | — |

**发送时的线上形状**（每一轮只给“本轮”user 消息挂 `AIMessage.attachments`）

1. 终端选区和文本类文件（由 R1 的 `AIAttachmentReader.isText` 判定）**内联**到 content：
   - 终端选区：`\n\n[Terminal selection: <filename>]\n<text>`（`NC:application/state/terminalSelectionAttachment.ts:98-118`）；
   - 文本文件：`\n\n[Attached file: <filename>]\n<text>`。超过 25 000 字符时，按超长用户输入的方式转存并做头尾截断（复用 `AIContextCompaction.fitLargeUserInput`）。
   
   这是有意偏离：Netcatty 把文本文件也作为 file part 发送，但 Chat Completions 对 `text/*` 的 file part 支持很差。
2. 图片：`AIWireAttachment(mediaType: image/*, data)`。
3. PDF：`application/pdf`，作为 file 发送（能力取决于提供商）。
4. 其他二进制不发送，只在 content 末尾附 `[Attached file not sent inline: filename=…, mediaType=…, N bytes. Use read_attachment if needed.]`。

| 协议 | 编码（只在 user 消息带附件时改成数组形式） |
|---|---|
| Chat Completions（`AIMessage.wireObject`，`Sources/MetcattyCore/AIClient.swift:149-`） | `content: [{"type":"text","text":…},{"type":"image_url","image_url":{"url":"data:<mt>;base64,<b64>"}},{"type":"file","file":{"filename":…,"file_data":"data:application/pdf;base64,…"}}]` |
| Responses（`Sources/MetcattyCore/AI/Wire/ResponsesCodec.swift:76-`） | `{"role":"user","content":[{"type":"input_text","text":…},{"type":"input_image","image_url":"data:…"},{"type":"input_file","filename":…,"file_data":"data:…"}]}` |
| Anthropic（`Sources/MetcattyCore/AI/Wire/AnthropicCodec.swift:190-`） | `[{"type":"text",…},{"type":"image","source":{"type":"base64","media_type":…,"data":…}},{"type":"document","source":{"type":"base64","media_type":"application/pdf","data":…}}]` |
| Gemini（`Sources/MetcattyCore/AI/Wire/GeminiCodec.swift:79-`） | `parts: [{"text":…},{"inlineData":{"mimeType":…,"data":…}}]` |

**历史回放**（`AIChatReplay.wireHistory`）：旧 user 消息**不带**二进制，改为占位文本。格式照 `NC:infrastructure/ai/harness/cattyHistoryReplay.ts:44-71`：

- `[Historical image attachment omitted from replay: filename=…, path=…, mediaType=…, N bytes]`
- 终端选区：`[Historical terminal selection omitted from replay: filename=…, lines=…, preview=…]`

模型需要再看旧附件时，调用 `read_attachment`（R1）。

**413 / 隐私**：413 重试时 `attachments` 置为 nil，并追加占位文本（第 5.3.7 节）。隐私开启时，带图片或 PDF 就 fail-closed（第 3 节）；文本附件已经内联，会随正文一起被替换。

**token 估算**：`AIContextBudget` 对每张图片计 1200（文件名含 snip / crop 时计 600），不计 base64 字符（附录 E §4.2）。由 B2 实现，因为该文件归 B2。

验收：

- core-checks：
  1. 四个 codec 各自的附件编码快照（带 / 不带附件，不带时 JSON 与现在逐字节相同）。
  2. `wireHistory` 中旧附件变为占位文本。
  3. 终端选区内联格式。
  4. 文本附件超长时转存。
  5. 20 MiB 上限。
  6. 旧聊天 JSON（没有 attachments 字段）能解码。
- ai-chat-selftest：`imageAttachmentWire`：假端点 `vision` 场景回显收到的部件类型，Chat / Responses / Anthropic / Gemini 四种协议各跑一次（假端点需要支持这四种路径；如果只支持 Chat，其余三种用 core-checks 快照代替）。`attachmentReplayPlaceholder`：第二轮请求中第一轮的图片变为占位文本。`deleteChatRemovesAttachments`。
- GUI：拖入、粘贴截图、“+”菜单；芯片移除；QuickLook 预览；超过上限时的提示；视觉警告条。

### 7.4 终端选区快捷入口

- 现状：终端右键菜单没有 AI 项（`Sources/Metcatty/App/AppModel+Workspace.swift:12-70`）。选区文本可以用 `view.getSelection()` 取得（`Sources/Metcatty/Terminal/MetTerminalView.swift:57`）。
- Netcatty：选区旁的 AI 浮动按钮，开关默认开（`SettingsAITab.tsx:1393-1407`）；附件格式 `terminal-selection-<YYYY-MM-DD-HH-mm-ss>.log`，`text/plain`，带 preview（≤80 字）和 lineCount（`terminalSelectionAttachment.ts:52-78`）。
- 设计：
  - 右键菜单：有选区时加“添加到 Catty Agent 对话”，位置在 Copy / Paste 之后（附录 F §4.10 建议 P1 用右键菜单）。点击后：打开 AI 面板（复用 `⌥⌘I` 的动作），把选区作为终端选区附件加入**该终端所在作用域**的草稿，并聚焦输入框。
  - 浮动按钮（P2，受 `ai.chatShortcuts.selectionAction` 开关控制）：在选区结束后 300 ms 内，于选区末端附近显示 22 pt 的 ✨ 按钮，5 秒后或选区清除时消失。SwiftTerm 的选区坐标需要通过 `MetTerminalView` 计算，实现时确认可行性（第 11 节 #9）。
  - 选区是否可能含密码：Netcatty 用 `isTerminalSensitiveInputActive` 阻止部分注入（附录 D §5.4）。Metcatty 不做额外拦截，但选区附件同样经过隐私层（开启时）。
- 文件：`AppModel+Workspace.swift`（只加一个菜单项，B3）、`Sources/Metcatty/Terminal/MetTerminalView.swift`（浮动按钮，B3）、`Sources/Metcatty/AI/Composer/AIComposerDraft+Attachments.swift`（新建）。
- 验收：
  - core-checks：选区附件的文件名、preview、lineCount 生成（纯函数 `AIChatAttachment.terminalSelection(text:now:)`）。
  - GUI：右键菜单项只在有选区时可用；加入后芯片显示行数；开关关闭后浮动按钮不出现。

### 7.5 思考深度芯片：完整档位表（移植 cattyReasoning.ts，加 off 档）

Netcatty 的档位表（`NC:infrastructure/ai/cattyReasoning.ts:17-27,346-400`；`CATTY_REASONING_LEVELS = ['off','low','medium','high']`，`NC:infrastructure/ai/composerPicker.ts:4`）：

| 风格 | 条件 | 档位 |
|---|---|---|
| anthropic | 不支持 thinking | 不显示 |
| anthropic | 非自适应（<4.6），可以关闭 thinking | off / low / medium / high |
| anthropic | 非自适应，不可关闭 | low / medium / high |
| anthropic | 自适应（4.6+ / 5+），可关闭，支持 xhigh（4.7+ / 5+） | off / low / medium / high / xhigh / max |
| anthropic | 自适应，可关闭，不支持 xhigh | off / low / medium / high / max |
| anthropic | 自适应，不可关闭（Fable / Mythos 5 等始终开启的系列） | low / medium / high（/ xhigh）/ max |
| google | Gemini 3 | 按模型：flash-lite-image 为 minimal / high；3.x pro 为 low / high 或 low / medium / high；flash 为 minimal / low / medium / high |
| google | 2.5 等不可关闭的模型 | low / medium / high |
| google | 可关闭（flash 系列） | off / low / medium / high |
| openai | 已知不支持（gpt-4o / 3.5 / gpt-5-chat 快照） | 不显示 |
| openai | 无法识别的模型 | custom 提供商且设置了显式默认值时为 low…max，否则不显示 |
| openai | DeepSeek V4 连续档位 | low / medium / high / xhigh / max |
| openai | codex-max / gpt-5.5，支持 none | **off** / low / medium / high / xhigh |
| openai | codex-max / gpt-5.5，不支持 none | low / medium / high / xhigh |
| openai | gpt-5.1+（支持 none） | **off / low / medium / high** |
| openai | gpt-5（minimal） | minimal / low / medium / high |
| openai | 其他 | low / medium / high |

**off 档的线上映射**（`cattyReasoning.ts:148-240`）：

| 风格 | off 的发送方式 |
|---|---|
| OpenAI | 模型支持 none 时发 `reasoning_effort: "none"`，否则什么都不发 |
| Anthropic | 自适应且可关闭的模型发 `thinking: {type: "disabled"}`，否则不发 |
| Gemini 2.5 | 可关闭时发 `thinkingBudget: 0, includeThoughts: false` |
| Gemini 3 | off 转为 minimal（模型有 minimal 时），否则不发 |

**Metcatty 与 Netcatty 的差异**（需要修）：

| # | 差异 | 证据 |
|---|---|---|
| 1 | codex-max / gpt-5.5 支持 none 时缺 off 档 | `Sources/MetcattyCore/AI/CattyReasoning.swift:41-43` |
| 2 | gpt-5.1+ 返回了 `fullLevels`（low…max），应为 off / low / medium / high | `CattyReasoning.swift:44` |
| 3 | Chat Completions 原样发送 effort，off 会变成 `reasoning_effort:"off"`（400） | `Sources/MetcattyCore/AI/Wire/ChatCompletionsCodec.swift:71` |
| 4 | Anthropic 的 off 被忽略（相当于使用模型默认），应在可关闭的模型上发 disabled | `Sources/MetcattyCore/AI/Wire/AnthropicCodec.swift:71` |
| 5 | Gemini 已正确实现 | `Sources/MetcattyCore/AI/Wire/GeminiCodec.swift:186-209` |
| 6 | Responses 的 `forceReasoning`（显式默认值时）未实现（阶段 2 遗留） | `cattyReasoning.ts:160-165`；PROGRESS 阶段 2“未采纳” |

**设计**：

- `CattyReasoning.levels` 按上表逐项对齐，移植 Netcatty 的 `anthropicAllowsDisabledThinking`、`anthropicSupportsExtraHighEffort`、`gemini3AdvertisedLevels`。
- 新增 `CattyReasoning.wireEffort(provider:model:resolved:) -> WireReasoning`，把 off 映射为 `.none` / `.disabled` / `.omit`。
- 三个 codec 改为读取映射后的值。
- 芯片菜单：首项“默认”，off 显示“关闭思考”（`ai.chat.thinkingOff`）。
- 验收：
  - core-checks：把 `NC:infrastructure/ai/cattyReasoning.test.ts` 中的模型名样例（约 40 个）转成表驱动断言；off 在三种协议下的请求体快照。
  - GUI：在 gpt-5.1、claude-opus-4.7、gemini-2.5-flash 下检查芯片档位。

### 7.6 历史搜索：拼音

- 现状：只按小写包含匹配，标题和正文分批搜索（`Sources/Metcatty/AI/Model/AIChatStore.swift:107-141`）。
- Netcatty：使用 `pinyin-pro` 依赖（`NC:electron-builder.config.cjs:171`）；性能经验是“纯 ASCII 文本直接跳过拼音、缓存只存中文”（`NC:docs/research/vault-host-search-performance.md:7`、`NC:docs/research/terminal-snippet-completion-performance.md:5`）。
- 设计（不引入新依赖）：
  - Core 新建 `Sources/MetcattyCore/AI/AIHistorySearchMatcher.swift`。
  - `matches(text, query) -> Bool`：先做字面小写包含 → 再做全角转半角、去空白的紧凑比较 → 文本含非 ASCII 字符且查询为纯 ASCII 字母时，用 `CFStringTransform(kCFStringTransformMandarinLatin)` + `kCFStringTransformStripDiacritics` 得到带空格的全拼，再做两种匹配：全拼去空格包含、首字母串包含。
  - 缓存：仅缓存含 CJK 的字符串，LRU 2 000 条，加锁（搜索在后台执行）。
  - “索引缓存上限”：标题的拼音结果随 `rows` 一起缓存，正文不缓存，只在扫描时计算，扫描上限仍是 80 条结果（现状）。
  - B0 先把 `searchChats` 中的匹配改为调用 `AIHistorySearchMatcher.matches`（桩实现为小写包含），B4 再填充实现。
- 验收：
  - core-checks：“部署服务器”能被 `bushu`、`bsfwq`、`fuwuqi` 匹配；ASCII 文本不进入缓存；全角“ＮＧＩＮＸ”能被 nginx 匹配；缓存上限生效。
  - GUI：历史抽屉中输入拼音首字母能搜到中文标题。

### 7.7 导出 netcatty-file 卡片

- 现状：system prompt 已经要求模型输出 `netcatty-file` 围栏块（`Sources/MetcattyCore/AI/CattySystemPrompt.swift:61`），但面板只把它当作普通代码块显示；导出也没有特殊处理（`Sources/MetcattyCore/AI/AIConversationExport.swift`）。
- Netcatty：
  - 识别规则：语言为 `netcatty-file`，块内**恰好一行** JSON `{name, content}`，每条消息最多 4 个，单块长度上限 6×256 KB+1024；JSON 不合法时按普通代码块显示（`NC:domain/chatTextFileOffers.ts:3-46`）。
  - 校验：name ≤128 字、不以 `.` 开头、扩展名为 txt / md / csv / tsv / json、不含非法字符、不是 Windows 保留名；content ≤256 KB 且不含 `\0`（`NC:domain/chatTextFile.shared.mjs:1-19`）。
  - 流式中不解析；卡片有预览（≤32 KB）和保存（`NC:components/ai/ChatFileReply.tsx:9-53`）。
  - 导出没有特殊处理（`NC:infrastructure/ai/conversationExport.ts` 中没有 netcatty-file 相关代码）。
- 设计：
  - Core 新建 `Sources/MetcattyCore/AI/AIChatTextFileOffers.swift`（解析和校验，规则照搬）。
  - `MarkdownView` 遇到已冻结的 `netcatty-file` 代码块、且解析成功时，渲染 `AIFileReplyCard`：图标、文件名、大小、“预览 / 隐藏预览”、“保存…”（`NSSavePanel`，默认文件名取 `name`，**永远不把 name 当路径**）。保存结果在卡片内提示：已保存 / 失败；用户取消时不提示。
  - 导出：Markdown 和 JSON 原样保留围栏（与 Netcatty 一致）；纯文本导出把卡片替换为 `[File: <name>]\n<content>`（Metcatty 新增，便于阅读）。
- 验收：
  - core-checks：合法、多行 JSON、超过 4 个、非法扩展名、保留名 `CON.txt`、content 含 `\0`、超过上限、流式标记（未闭合的围栏不解析）；纯文本导出的格式。
  - GUI：卡片预览和保存；用户取消不提示；不合法时显示为普通代码块。

---

## 8. 阶段 5 遗留项的归属

| # | 遗留项（PROGRESS:53-61） | 建议 | 批次 |
|---|---|---|---|
| 1 | GUI 手动核对（Always 菜单、confirm 红卡、权限芯片、安全页、快捷消息、导出、撤销、用量环、历史搜索、后台作业卡片） | 阶段 6 动工**之前**，由用户在 B0 合并后的构建上核对一遍（B0 只是机械拆分，正好用来验证拆分没有改变行为） | B0 之后的人工步骤 |
| 2 | 工作区作用域、`/chats`、`/rebind` | 第 4 节 | B2 |
| 3 | `Host.aiMode`、授权规则导入导出、规则文件互通 | 第 1、2 节 | B1 |
| 4 | `terminal_poll` 流式监控命令限流 | 移植 `NC:infrastructure/ai/harness/terminalMonitorGuard.ts:4-97`：令牌桶 burst 10、每 2 s 补 1 个；每批最多 3000 字符、每行 500 字符；持续过载 30 s 后返回 stop；`isStreamingMonitorCommand` 识别 watch / `-f` / `--follow`。Core 新建 `Sources/MetcattyCore/AI/TerminalMonitorGuard.swift`。在 `terminalPoll`（`Sources/Metcatty/AI/Tools/P1ToolHandlers.swift:420`）中，作业命令属于监控命令时启用；key 为 `chatId:jobId`；`forget` 时 `clearPrefix`（`NC:infrastructure/ai/harness/agentRuntime.ts:93`；调用点 `NC:infrastructure/ai/harness/capabilityTools.ts:1113-1152`） | B4 |
| 5 | 后台作业仅在内存，退出即丢 | **不持久化活作业**：应用退出时 PTY / SSH 会话也会关闭，作业进程会收到 SIGHUP，持久化之后也无法继续监控。改为：作业记录进入 SessionState（第 5.3.4 节），重注入时说明“状态未验证”（与 Netcatty 语义一致）；重启后对未知 jobId 执行 `terminal_poll`，返回 `{error: "Job <id> is no longer tracked (the app restarted or the job expired). Use terminal_read_context to inspect the terminal."}` | B2（SessionState），错误文案在 B4（P1ToolHandlers） |
| 6 | 提示条 | 第 4.3 节 | B2 |
| 7 | 思考芯片完整表和 off 档 | 第 7.5 节 | B4 |
| 8 | 历史搜索拼音、索引缓存上限 | 第 7.6 节 | B4 |
| 9 | 导出 netcatty-file | 第 7.7 节 | B4 |
| 10 | 跳转导航、代码高亮 | 第 7.1、7.2 节 | B4 |
| 11 | 附件、终端选区快捷入口 | 第 7.3、7.4 节 | B3 |
| 12 | 设置页“网络搜索” | 第 6 节 | B3 |
| 13 | 工具访问 / 隐私 | 第 3 节 | B1 |
| 14 | 上下文 P2（两阶段、裁剪、守卫、归档、SessionState、413 回放） | 第 5 节 | B2 |
| 15 | P1 工具返回字段未确认、`snippets_run` 的 wait 参数 | 归 R1（part-tools） | R1 |
| 16 | 自动压缩不写回 | 保持与 Netcatty 一致，不写回；两阶段预热可以降低重复摘要的延迟 | 不做 |
| 17 | 阶段 4 遗留：标题 history 模式和命名偏好、自定义请求头编辑界面 | 不在本次范围，列入阶段 7 候选；如果有余力，放在 B3（设置页） | 可选 |
| 18 | 阶段 2 遗留：Gemini 区分“提示词被拦截”和“输出被拦截”、Responses forceReasoning | forceReasoning 并入第 7.5 节；Gemini 拦截区分列入候选 | B4 / 可选 |
| 19 | `AIAgentModel.swift` 占位文件、`UnimplementedParser.swift` | 按“不删文件”的约定，由用户决定 | — |

---

## 9. 批次划分

### 9.1 总览

```mermaid
flowchart LR
  B0[B0 骨架与拆分\n串行·先合并] --> G[用户 GUI 核对阶段 5]
  B0 --> B1[B1 权限与隐私]
  B0 --> B2[B2 作用域与上下文]
  B0 --> B3[B3 设置·网络搜索·附件]
  B0 --> B4[B4 界面细节与工具守卫]
  B0 --> R[R1 工具批次 A1/A2/B/C]
  B1 --> M[合并：数量断言·PROGRESS]
  B2 --> M
  B3 --> M
  B4 --> M
  R --> M
```

- B0 是机械改动：拆分文件、建桩、预留钩子，**不改变行为**。它与 R1 的 B0 合并为同一个批次（看板 #4 已确认）。
- B1–B4 之间没有编译依赖，可以并行。它们只依赖 B0 建好的类型和桩。软依赖只有一处：B1 的 `protect` 处理附件时用到 `AIWireAttachment` 类型，这个类型由 B0 建好；B3 负责附件的产生。两边各自用桩数据测试。
- R1 的 C 批次（web_search / 附件工具）依赖 B0 建好的 `WebSearchConfig.swift` 和 `AIChatAttachment.swift`，不依赖 B3。

### 9.2 B0：骨架与拆分（串行，必须先合并）

| 文件 | 动作 |
|---|---|
| `Sources/Metcatty/AI/Model/AISettingsStore.swift` | `private enum Keys` 改为 internal 的 `AISettingsKeys`；`write` 改为 internal；新增 `@ObservationIgnored let webSearch: AIWebSearchSettings`、`let privacy: AIPrivacySettings`（子对象本身是 @Observable，注入 defaults、secrets、persist） |
| `Sources/Metcatty/AI/Model/AIWebSearchSettings.swift`、`AIPrivacySettings.swift`（新建空类） | 只有 init，之后分别归 B3 / B1 |
| `Sources/MetcattyCore/AI/WebSearchConfig.swift`（新建） | 第 6.3 节的类型（完整），之后归 B3 |
| `Sources/MetcattyCore/AI/AIChatAttachment.swift`（新建） | 第 10 节的类型（完整），之后归 B3 |
| `Sources/MetcattyCore/SecretStore.swift` | `case webSearchKey(providerId: String)` 和 account，之后归 B3 |
| `Sources/MetcattyCore/AI/CattyTools.swift` | `static func available(webSearchReady: Bool) -> [AgentToolSpec]`（桩：返回 all，并在未就绪时过滤 web_search），之后归 R1 |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift` | ① `Run` 加 `let context = AIRunContextState()`、`var privacy: AIPrivacySession?`；② `engine.complete` 闭包改为调用 `protectForModel` / `restoringSink` / `restoreCompletion` / `retryAfter413` 钩子；③ 288 和 600 改用 `CattyTools.available`；④ `send(_:attachments:scope:)` 透传附件；⑤ `forget` 中调用 `cleanupAttachments(id)`、`run.context.reset()`；⑥ `mirror` 末尾调用 `contextDidAppend(message, session:, run:)`；⑦ 把 93-150 行（作用域）剪切到 `+Scope.swift`，589-756 行（上下文）剪切到 `+Context.swift`，`systemPrompt(for:)` 从 AIAgentTools.swift 剪切到 `+Prompt.swift`。之后**主文件归 B2** |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime+Scope.swift` / `+Context.swift` / `+Prompt.swift` / `+Permission.swift` / `+Privacy.swift` / `+Slash.swift` / `+Attachments.swift`、`AIRunContextState.swift`（新建） | 搬入的代码和空桩。归属：Scope / Context / Slash / RunContextState 归 B2；Prompt / Permission / Privacy 归 B1；Attachments 归 B3 |
| `Sources/MetcattyCore/AI/AIPrivacy.swift`（新建桩） | `AIPrivacySession` 空壳（protect 原样返回），之后归 B1 |
| `Sources/Metcatty/AI/AIAgentTools.swift` | 214/241/357/394 改为调用 `effectivePermissionMode`；`fit` 传 `redact: redactToolResults`；86 行之后加 `handleP2` 分派；`scopeSessions` 改为调用 `sessions(for:)`。之后**冻结**（只有 R1 可以改 P2 分派那一行，B0 之后原则上不再改） |
| `Sources/Metcatty/AI/Tools/P2ToolHandlers.swift`（新建） | `handleP2` 返回 nil，之后归 R1 |
| `Sources/MetcattyCore/AI/ToolResultFitting.swift` | `fit(... redact: Bool = true)` 参数，之后归 B2 |
| `Sources/MetcattyCore/AI/AIAgentEngine.swift` | `send(_ text:, attachments: [AIWireAttachment] = [])`，之后归 B3 |
| `Sources/MetcattyCore/AIClient.swift` | `AIMessage.attachments: [AIWireAttachment]?` 字段（编码时暂时忽略），之后归 B3 |
| `Sources/MetcattyCore/AI/AIChatModels.swift` | 把 8-40 行（Scope）剪切到 `AIChatScope.swift`（之后归 B2）；`AIChatMessage.attachments: [AIChatAttachment]?`。主文件之后归 B3 |
| `Sources/MetcattyCore/AI/AIQuickMessages.swift` | `AISlashCommand.systemEntries` 数据表，之后归 B2 |
| `Sources/Metcatty/AI/Composer/AIComposer.swift` | 系统命令表改读 Core；`execute` 改为委托 `app.ai.perform`；把 `PermissionModeChip` 剪切到 `AIComposerPermissionChip.swift`（归 B1），把 `ModelPickerChip` / `ThinkingChip` / `ContextUsageRing` 剪切到 `AIComposerChips.swift`（归 B4）；预留附件芯片条的位置 `AIComposerAttachmentStrip(draft:)`（桩，归 B3）。主文件之后归 B3 |
| `Sources/Metcatty/AI/Messages/AIMessageViews.swift` | 用户气泡中调用 `AIUserAttachmentStrip(message:)`（桩在 `Messages/AIAttachmentViews.swift`，归 B3）。主文件之后归 B4 |
| `Sources/Metcatty/App/Settings/AISettingsTab.swift` | 把 `AIChatSettingsPage`、`AISecuritySettingsPage`（含两个 sheet）剪切到 `AISettingsChatPage.swift`（归 B2，聊天页只放历史和快捷消息，B2 不改它，见 9.3 注）、`AISettingsSecurityPage.swift`（归 B1）；Page 枚举加 `.webSearch`；聊天页末尾放 `AIPrivacySection()` / `AIChatShortcutsSection()` 桩（`AISettingsPrivacySection.swift`，归 B1）；网络搜索页桩 `AISettingsWebSearchPage.swift`（归 B3）。主文件之后冻结 |
| `Sources/Metcatty/AI/Model/AIChatStore.swift` | `searchChats` 改用 `AIHistorySearchMatcher.matches`（桩在 Core，归 B4）。主文件之后归 B2 |
| `Resources/Localization/zh-Hans.lproj/Localizable.strings`、`en.lproj/Localizable.strings` | 末尾加 `/* === Stage 6 · B1 === */` 到 `B4`、`R1-A1/A2/B/C` 分段注释；各批次**只**在自己的段内追加 |
| `Tests/CoreChecks/main.swift` | 注册 `stage6B1Checks()`…`stage6B4Checks()`（以及 R1 的若干组），各自是独立文件中的空函数 |
| `Sources/Metcatty/AI/Runtime/AIChatSelfTest.swift` | 调用 `stage6SelfTests(B1)` 等扩展函数（每批一个 `AIChatSelfTest+B<n>.swift`） |
| `scripts/ai-fake-endpoint.py` | 新增场景 `echo`（把请求体写入日志）、`toolarge413`（首次返回 413）、`script`（按请求序号返回预设回复）、`vision`（回显 user content 的部件类型） |

B0 验收：五条回归命令全部通过；core-checks / selftest 的结果条数与阶段 5 一致；新增的空函数被调用；`git diff` 中只有移动和桩代码（审查要点：剪切前后函数体逐字一致）。

### 9.3 文件归属表（B0 之后）

| 文件 | 拥有者 | 其他批次的约束 |
|---|---|---|
| `MetcattyCore/Models.swift`（Host 段） | B1 | R1 不改 Host 段 |
| `MetcattyCore/AI/CattySystemPrompt.swift` | B1 | — |
| `MetcattyCore/AI/PermissionGrants.swift`（只改 encode）、`PermissionGrantsInterop.swift` | B1 | — |
| `MetcattyCore/AI/AIPrivacy.swift`、`SecretRedactor.swift` | B1 | — |
| `Metcatty/Vault/HostEditor.swift`、`App/AppModel.swift`（只改 importNetcatty） | B1 | — |
| `AIAgentRuntime+Prompt/+Permission/+Privacy.swift`、`AIComposerPermissionChip.swift`、`AISettingsSecurityPage.swift`、`AISettingsPrivacySection.swift`、`AIPrivacySettings.swift`、`AISettingsStore+Grants.swift` | B1 | — |
| `AIAgentRuntime.swift`（主文件）、`+Scope/+Context/+Slash.swift`、`AIRunContextState.swift` | B2 | 其他批次通过 B0 预留的钩子接入，不改主文件 |
| `MetcattyCore/AI/AIChatScope.swift`、`AIChatsListing.swift`、`AIQuickMessages.swift` | B2 | — |
| `MetcattyCore/AI/AIContextBudget.swift`、`AIStaleContextPruner.swift`、`AISessionState.swift`、`ToolResultFitting.swift` | B2 | B3 的视觉 token 由 B2 实现 |
| `Metcatty/AI/Model/AIChatStore.swift`、`AI/Panel/AIPanelViews.swift`、`AI/AIAgentPanel.swift`、`AISettingsChatPage.swift` | B2 | — |
| `MetcattyCore/AI/WebSearchConfig.swift`、`AIChatAttachment.swift`、`SecretStore.swift`（新 case） | B3 | R1 只读 |
| `MetcattyCore/AIClient.swift`、`AI/AIAgentEngine.swift`、`AI/AIChatModels.swift`、`AI/Wire/ChatCompletionsCodec.swift`、`ResponsesCodec.swift`、`AnthropicCodec.swift`、`GeminiCodec.swift` | B3 | **注意**：B4 的思考 off 映射也要改这三个 codec，统一由 B3 修改（B4 提供 `CattyReasoning.wireEffort`，B3 在 codec 中调用）。见“冲突说明” |
| `Metcatty/AI/Composer/AIComposer.swift`、`ComposerTextView.swift`、`AIComposerDraft+Attachments.swift`、`Messages/AIAttachmentViews.swift`、`AIAgentRuntime+Attachments.swift`、`AISettingsWebSearchPage.swift`、`AIWebSearchSettings.swift` | B3 | — |
| `App/AppModel+Workspace.swift`（只加菜单项）、`Terminal/MetTerminalView.swift`（浮动按钮） | B3 | — |
| `MetcattyCore/AI/CattyReasoning.swift`、`CodeHighlighter.swift`、`AIChatJumpNav.swift`、`AIHistorySearchMatcher.swift`、`AIChatTextFileOffers.swift`、`AIConversationExport.swift`、`TerminalMonitorGuard.swift` | B4 | — |
| `Metcatty/AI/Markdown/MarkdownView.swift`、`Messages/AIMessageViews.swift`、`Composer/AIComposerChips.swift`、`Tools/P1ToolHandlers.swift` | B4 | R1 的 P2 处理器放在独立文件，不改 P1ToolHandlers |
| `Metcatty/AI/AIAgentTools.swift`、`App/Settings/AISettingsTab.swift` | B0 之后冻结 | R1 只能动 handleP2 那一行（B0 已经加好，原则上不需要再改） |
| `CattyTools.swift`、`CattyToolsP2.swift`、`P2ToolHandlers.swift`、`P2*Handlers.swift`、`WebSearch.swift`、`AIAttachments.swift`、`AIURLFetch.swift`、`NetworkAddressPolicy.swift`、`VaultStore.swift`、`TransferQueue.swift`、`SSHSession.swift` | R1 | 平台批次不碰 |
| Localizable.strings（两种语言） | 分段共享 | 每批只追加到自己的段 |
| `Tests/CoreChecks/main.swift`、`AIChatSelfTest.swift`、`scripts/ai-fake-endpoint.py` | B0 之后冻结 | 各批次只改自己的 `AIStage6B<n>Checks.swift` / `AIChatSelfTest+B<n>.swift` |

**冲突说明（codec）**：思考 off 映射（第 7.5 节）和附件编码（第 7.3 节）都要改三个 codec。指定 **B3** 为 codec 的唯一修改者：B4 只改 `CattyReasoning.swift`，提供 `wireEffort` 的纯函数和测试；B3 在 codec 中改为调用 `wireEffort`。如果 B4 先完成，B3 合并时调用；如果 B3 先完成，B4 的函数签名在 B0 中先建桩（`wireEffort` 返回旧行为），B0 负责这个桩。

### 9.4 各批次内容与验收

| 批次 | 内容（章节） | core-checks 新增断言（文件） | ai-chat-selftest 场景 | GUI 手动核对 |
|---|---|---|---|---|
| **B1 权限与隐私** | 1、2、3 | `Tests/CoreChecks/AIStage6B1Checks.swift`：aiMode 解码、编码、生效模式表、导入置 nil、合并保留、prompt overrides（1.6，6 条）；Interop 11 条（2.6）；AIPrivacy 8 条（3.5） | `hostObserverBlocksWrite`、`hostConfirmOverridesAuto`、`grantDoesNotBypassObserver`、`privacyRoundTrip`、`privacyUnknownToken`、`privacyFailClosed`、`privacyEpochChange` | 主机编辑页 Catty 分节；芯片小锁；审批卡片“主机设置”行；规则导出后在 Netcatty 中导入；导入确认框和报告；隐私卡片、sheet 校验；快捷入口开关 |
| **B2 作用域与上下文** | 4、5、8#5/#6 | `AIStage6B2Checks.swift`：scope 迁移、rank 7 条、斜杠解析、chats 列表、rebind 解析、快捷消息隐藏（4.5）；裁剪 4 条、只读判定、守卫、句柄、重注入、两阶段、归档文案、写回放、413 计数、Anthropic 合并、视觉 token（5.6） | `globalScopeNoSessions`、`rebindStopsRunning`、`paneScopeIsolation`、`stalePruneUnderPressure`、`summaryFailFallback`、`retry413Once`、`writeReplayAfter413`、`prewarmUsed` | 标签页 / 窗格切换；`/chats` 提示条；`/rebind`；没有终端时的空状态；“继续与 <主机> 的对话”；长会话性能；在压缩中停止 |
| **B3 设置·网络搜索·附件** | 6、7.3、7.4 | `AIStage6B3Checks.swift`：isReady 真值表、配置解码、钥匙串 account（6.4）；四个 codec 的附件快照（不带附件时逐字节不变）、历史占位、选区内联、超长转存、20 MiB、旧 JSON 解码（7.3）；选区附件生成（7.4） | `webSearchToolGating`、`imageAttachmentWire`、`attachmentReplayPlaceholder`、`deleteChatRemovesAttachments` | 网络搜索子页全部控件；拖入、粘贴截图、“+”菜单；芯片和 QuickLook；超过上限的提示；视觉警告；终端右键“添加到 Catty Agent 对话”；浮动按钮 |
| **B4 界面细节与工具守卫** | 7.1、7.2、7.5、7.6、7.7、8#4 | `AIStage6B4Checks.swift`：高亮各语言族与上限（7.1）；跳转条目（7.2）；思考档位表约 40 例与 off 映射（7.5）；拼音 4 条（7.6）；netcatty-file 8 条与纯文本导出（7.7）；监控守卫：令牌桶、抑制计数、30 s 停止、`isStreamingMonitorCommand` 正反例（`tail -f`、`journalctl --follow`、`watch df`、`tail -n 5` 为假） | `monitorPollThrottled`（后台作业跑 `yes \| head -c 10M` 一类大输出命令，连续 poll，断言出现 `monitor batches suppressed`）；`unknownJobAfterRestart` | 代码块深色和浅色颜色；跳转导航；思考芯片档位与“关闭思考”；拼音搜索；文件卡片预览和保存 |

**每个批次的通用退出条件**：`swift build`、`swift build -c release`、`swift run core-checks`、`scripts/ai-e2e.sh`、`scripts/ai-chat-selftest.sh` 全部通过；AI 新代码在 `-strict-concurrency=complete` 下没有新增告警；zh-Hans 通过 `plutil -lint`；PROGRESS 由合并阶段统一更新，各批次不改。

---

## 10. 跨部分契约（看板 #3 发布，R1 在 #4 确认）

| 契约 | 内容 | 拥有者 |
|---|---|---|
| 网络搜索设置键 | UserDefaults `ai.webSearch`（`WebSearchConfig` JSON）；钥匙串 `SecretKey.webSearchKey(providerId:)` → `ai.webSearch.<providerId>.apiKey`；读取接口 `app.aiSettings.webSearch.{config, hasKey(_:), apiKey(for:), isReady}`；maxResults 1–20，默认 5；`CattyTools.available(webSearchReady:)` 与 `CattyPromptContext.webSearchEnabled` 使用同一个值 | 类型和设置：R2（B0 建，B3 维护）；请求：R1 |
| 附件数据模型 | `AIChatAttachment {id, filename, mediaType, filePath?, sizeBytes?, terminalSelection?, lineCount?, previewText?, inlineText?}`；`AIChatMessage.attachments: [AIChatAttachment]?`（持久化）；`AIWireAttachment {mediaType, filename?, data: Data}`；`AIMessage.attachments: [AIWireAttachment]?`（只挂在本轮 user 消息上，codec 编码，历史回放时换成占位文本）；存储目录 `AIChats/attachments/<chatId>/<id>-<filename>`；上限 20 MiB | 类型：R2（B0 建，B3 维护）；Reader / 工具：R1 |
| Host.aiMode 门禁 | `Host.aiMode: AIPermissionMode?`；`AIAgentRuntime.effectivePermissionMode(hostId:)` = `stricter(global, host.aiMode ?? global)`；`evaluateTool` 内部按传入的 hostId 取值；vault 写工具的字段白名单排除 aiMode；针对某台主机的 vault 写工具传该主机 id，新建类工具传 nil | R2（B1）；白名单：R1（A1） |
| 隐私替换钩子 | 唯一出口是 `engine.complete` 闭包：`prepareRequest` → `protectForModel` → `client.complete(onEvent: restoringSink)` → `restoreCompletion`（工具参数严格还原）；摘要和标题请求也经过它；隐私开启时 `ToolResultFitter.fit(redact: false)`；二进制附件和非文本结果报 `AI privacy protection cannot inspect this attachment. Use a text attachment instead.`；设置键 `ai.privacy` | R2（B1）；工具侧的报错文案：R1（C） |
| B0 合并 | 平台和工具两边的 B0 合并为一个批次，内容见 9.2，加上 R1 part-tools 中的 B0 项 | 整合员指定 |

---

## 11. 未确认项

| # | 事项 | 影响 | 建议 |
|---|---|---|---|
| 1 | Metcatty 是否存在“导出为 Netcatty 格式”的路径（只找到了导入） | 中：如果存在，需要去掉 aiMode | 实施 B1 时 grep `NetcattyImporter` 以外的导出代码 |
| 2 | PROGRESS 中“normalize / disabled”的原意 | 低：两种理解都已处理（2.3） | 与用户确认 |
| 3 | 导入的高危前缀命令规则（`rm *` 等）是直接拒绝，还是保留并警告 | 中：安全与互通之间的取舍 | 倾向拒绝，与“始终允许”的限制一致；需要用户决定 |
| 4 | 隐私模式下 system prompt 中的主机名被替换后，模型的可用性（无法说出主机名） | 低–中 | 与 Netcatty 一致；实测后再决定是否给 label 开白名单 |
| 5 | `AIChatPersistence` 写文件的权限是否是 0600 | 中：隐私开启后聊天 JSON 里有明文 | 读 `Sources/MetcattyCore/AI/AIChatPersistence.swift` 的写入调用后决定 |
| 6 | 会话恢复时是否沿用标签页 id（让 rank 3 续接能跨重启生效） | 低–中：涉及 `Terminal/Workspace.swift` 和恢复逻辑（非 AI 文件） | 可选，需要用户同意改动非 AI 文件 |
| 7 | 某些网关是否会先返回 200、再在流中报 413 | 低：已用 `discardEmptyPlaceholder` 兜底 | 实测 |
| 8 | 模型是否支持视觉的判定来源（`ModelDiscovery` 是否带 vision 元数据） | 低：没有元数据时不显示警告 | 读 `Sources/MetcattyCore/AI/ModelDiscovery.swift` |
| 9 | SwiftTerm 能否取得选区的屏幕坐标，用于放置浮动按钮 | 低：右键菜单是保底方案 | B3 实施时做原型验证 |
| 10 | 四种协议对 PDF file part 的实际支持（尤其是 OpenAI 兼容中转） | 中 | 先只对官方提供商启用 PDF；其他提供商退化为“不内联 + read_attachment” |
| 11 | `AIProviderError` 新增 `privacyUnavailable` 分类应该放在哪个文件（`AIErrorClassifier` 的位置） | 低 | B1 实施时确认 |
| 12 | 假端点能否覆盖 Responses / Anthropic / Gemini 三种路径的附件回显 | 低：不能时改用 codec 快照 | B0 实施时确认 |
| 13 | `cattyReasoning.test.ts` 中的模型名样例能否全部用于 Metcatty 的命名（自定义提供商前缀，如 `openai/gpt-5.1`） | 低 | B4 转写时逐条核对 |
