# Catty Agent（AI 功能）诊断报告

> 日期：2026-12-09　范围：Metcatty `Sources/MetcattyCore/AIClient.swift`、`Sources/Metcatty/AI/*`、AI 设置页、终端/SSH 会话 `execute`
> 方法：逐行静态审查 + 本机已有工具实测（swift 6.4 CLT、python3 3.13 标准库），未安装任何软件，未调用付费 API，未读取钥匙串中的真实密钥。
> 本任务只做诊断，`Sources/` 下文件均未修改。

## 1. 概览

| 维度 | 结论 |
|---|---|
| 构建 | `swift build` 通过；默认配置全量重编译项目内 **0 条警告**；`-strict-concurrency=complete` 下 AI 相关只有 1 条（`AIClient.swift:78`，Swift 6 模式下是 error） |
| 协议兼容性 | 解码器很严格：15 个响应样例里 **7 个整段解码失败**（缺 `type`/`id`/`arguments`/`role`、`arguments` 为对象、`content` 为数组、HTTP 200 + error），面板只显示一行看不出原因的系统文案 |
| 推理模型 | `reasoning_content` 被丢弃 → DeepSeek 思考模式 + 工具调用的第二轮请求 **必然 400**（假端点按官方规则复现） |
| 代理循环 | `stop()` / `reset()` 与审批 continuation 之间存在竞态：留下**孤儿 tool 消息**、**永久挂起的审批卡片**，还会让**两个 runLoop 并发**，下一次请求 400 |
| 命令执行 | 本地：后台子进程会让 `readDataToEndOfFile` 一直阻塞，取消无效，信号退出被当作“exit 15”；SSH：没有超时，取消后通道泄漏，UTF-8 在分块边界被切坏，被取消时报 exit 0 |
| 体验 | 非流式请求 + 120 s 超时，推理模型容易超时；Markdown 只解析行内语法，多行代码块被压成一行；默认按钮快捷键可能让回车直接批准命令；“键入到终端”走广播通道 |

共确认 **24 个问题**：P0 × 3，P1 × 10，P2 × 11。12 个已知可疑点的结论见第 3 节。

---

## 2. 问题清单（按严重程度排序）

### P0

#### D-01｜P0｜响应解码过严，常见变体整段失败（可疑点 1、3）
- **现象**：使用部分中转、旧版 Ollama、自建网关或某些兼容层时，每次请求都失败，面板显示 `⚠︎ The data couldn’t be read because it is missing.` 或 `...isn’t in the correct format.`，看不出是哪个字段出的问题。
- **根因**：
  - `AIToolCall` 用的是合成的 `Decodable`，`id: String`（`AIClient.swift:11`）、`type: String = "function"`（`:12`）、`Function.arguments: String`（`:9`）都是必填，而且类型固定。`var` 属性即使有默认值，合成的 `init(from:)` 仍然要求键存在。
  - `AIMessage.init(from:)` 中 `role` 必填（`:36`），`content` 只接受 `String`（`:37`，`decodeIfPresent(String.self)` 遇到数组会抛 typeMismatch）。
  - `Response` 只认 `choices`（`:131-134`）。HTTP 200 + `{"error":...}` 会报 keyNotFound，真正的错误信息被吞掉。
  - 错误通过 `error.localizedDescription` 直接显示（`AIAgentModel.swift:135`），`DecodingError` 的 codingPath 丢失了。
- **证据**：`/tmp/metcatty-ai-diag/decode_test.out` 中 B1/B2/B3/B4/D1/E1/E2 失败，例如
  `keyNotFound(type) at choices.Index 0.message.tool_calls.Index 0`、
  `typeMismatch(String) at choices.Index 0.message.content — Expected to decode String but found an array instead.`；
  端到端测试（项目原始 `AIClient.swift` + 假端点）的场景 2/3/4/6 结果相同（`e2e.out`）。
  另外，`content` 缺失（D2）和 `content: null`（D3）**能**正常解码。
- **修复建议**：为 `AIToolCall` 手写 `init(from:)`：`id` 缺失或为空时生成 `call_<uuid>`，`type` 缺失时默认为 `"function"`；`arguments` 兼容 String / Object / 缺失（Object 用 JSONSerialization 转回字符串，缺失时为 `"{}"`）。`role` 缺失时默认为 `.assistant`。`content` 兼容 String / `[{"type":"text","text":…}]`（拼接 text 部分）/ null。响应在解码前先检查顶层 `error` 字段，并给出“提供商返回错误：…”。解码失败时显示 codingPath 和响应体前 300 字。在 core-checks 中加入这些样例作为回归测试。

#### D-02｜P0｜`reasoning_content` 被丢弃，DeepSeek 思考模式多轮工具调用 400（可疑点 2）
- **现象**：DeepSeek 开启思考模式（以及 Kimi thinking 等同类实现）时，模型第一次发起 `run_command`，用户批准后第二轮请求返回 400：`Missing reasoning_content field in the assistant message at message index 2`。推理内容也从不在界面上显示。
- **根因**：`AIMessage.CodingKeys` 没有 `reasoning_content`（`AIClient.swift:28-32`），解码时直接忽略，`history.append(reply)`（`AIAgentModel.swift:122`）回传时也就没有这个字段。DeepSeek 官方文档写明：请求带 `tools` 时，后续所有请求都必须完整回传 `reasoning_content`，否则返回 400（[DeepSeek 思考模式文档](https://api-docs.deepseek.com/zh-cn/guides/thinking_mode/ "携带 tools 的请求必须在后续请求中完整回传 reasoning_content，否则返回 400")；社区也有相同报错，例如 [pydantic-ai #3629](https://github.com/pydantic/pydantic-ai/issues/3629 "DeepSeek 工具调用缺少 reasoning_content 返回 400 的报错原文")）。Metcatty 每次请求都带 `tools`（`AIClient.swift:121`），所以必然触发。
- **证据**：`decode_test.out` C1/C2 显示回传 JSON 中已经没有 reasoning_content；`e2e.out` 场景 5：`reply(content="", tools=["run_command"]) → ⚠︎ AI request failed (400): {"error": {"message": "Missing reasoning_content field in the assistant message at message index 2 ..."}}`；`requests.log` 第 2 次 /deepseek 请求的 assistant 消息只有 `content`/`role`/`tool_calls`。
- **修复建议**：`AIMessage` 增加 `reasoningContent: String?`，按原字段名解码并回传。更通用的做法是保留 assistant 消息中所有未知字段（`[String: JSONValue]` 透传，参考 Netcatty `providerContinuation.ts` 的 `openAIChatAssistantFields`），以兼容 `reasoning`、`thinking`、`signature` 等变体。UI 中把推理内容显示为可折叠的“思考过程”。

#### D-03｜P0｜`stop()`/`reset()` 与审批 continuation 竞态：历史损坏、卡片永久挂起、runLoop 并发（可疑点 8）
- **现象**：
  1. 模型一次返回多个 tool_call 时，在第 1 个审批卡片处点“停止”，会立刻出现第 2 张“等待批准”卡片，而且永远不会结束。之后再发消息，请求 400：assistant 的 tool_calls 缺少对应的 tool 消息。
  2. 在等待审批时点“新对话”，新对话的第一条消息就 400，system prompt 也丢了。
  3. 停止后立刻发新消息，旧 runLoop 的 `defer { isRunning = false }` 会把新循环的运行状态清掉，停止按钮和进度条消失。
- **根因**：
  - 取消 Task 不会唤醒 `withCheckedContinuation`（`AIAgentModel.swift:153`）。`stop()` 只拒绝了**当时已有**的 pending 卡片（`:71-75`）。旧 runLoop 被唤醒后继续 `for call in calls`（`:127`），为下一个 call 新建卡片并再次挂起；它不检查 `Task.isCancelled`。
  - `stop()` 直接写 `isRunning = false`（`:76`），但旧循环还活着，`send()` 的 `guard !isRunning`（`:81`）就被绕过了。`runTask` 被覆盖后，旧 Task 已经无法再取消。
  - `reset()`（`:61-67`）resume 后**没有把 continuation 置 nil**（`:63`），也没有设置 state。它清空 `history` 之后，被唤醒的旧循环又执行 `history.append(AIMessage(role: .tool, …))`（`:129`），写进了新对话的 history。因为 `history` 非空，`send()` 不再插入 system prompt（`:84`）。
  - 目前没有发生 double resume 崩溃，只是因为 `items` 被清空，UI 上点不到旧卡片。
- **证据**：`/tmp/metcatty-ai-diag/stop_race.out`（逻辑逐行照搬源码）：
  - 场景 1：`[stop() 之后] isRunning=false 存活runLoop=1 待审批卡片=["du -sh /var"] history=[system, user, assistant[tool_calls: call_A,call_B], tool[tool_call_id: call_A]]`
  - 场景 2：`[reset() 之后] ... history=[tool[tool_call_id: call_A]]` → `[新对话第一次 send()] history=[tool[tool_call_id: call_A], user, assistant]`
  - 场景 3：`reset 后卡片 state=rejected，continuation 是否仍非 nil：true`
- **修复建议**：每次运行分配一个 generation/runId，`runLoop` 在每个 await 之后检查 `Task.isCancelled` 和 generation 是否一致，不一致就直接返回，不写 history 和 items。`handle` 用 `withTaskCancellationHandler` 包住 continuation，取消时 resume `.reject` 并置 nil。把 resume 收口到 `resolve(request:)`，统一完成 resume、置 nil 和设置 state，避免重复 resume。`stop()` 之后补齐未回应的 tool_call（写入“用户已取消”的 tool 消息），或者回滚到本轮的 user 消息。`isRunning` 只由当前 generation 的循环维护。`reset()` 要等旧任务结束，或者靠 generation 隔离。

### P1

#### D-04｜P1｜非流式 + 120 s 超时，推理模型/长回答超时且无进度（可疑点 7）
- **根因**：`URLRequest(url:timeoutInterval: 120)`（`AIClient.swift:111`）。`timeoutInterval` 是两次收到数据之间的空闲超时，而非流式响应在生成完成前一个字节都不发，所以它实际等于总时长上限。请求体里没有 `stream`（`requests.log`：`stream= None`）。面板只有一个 `ProgressView`（`AIAgentPanel.swift:40-42`）。
- **证据**：静态分析；`requests.log` 中所有请求都没有 `stream` 字段。`cancel.out` 证明请求在生成期间可以被取消，但没有任何中间输出。
- **修复建议**：改用 SSE（`stream: true` + `URLSession.bytes(for:)`），按 `choices[].delta` 增量拼接 content、reasoning_content 和 tool_calls（按 index 合并 arguments 片段）。超时改为“首字节超时 + 流空闲超时”，可配置。不支持流式的端点自动回退到非流式。

#### D-05｜P1｜Base URL 不做规范化（可疑点 11）
- **根因**：只去掉末尾 `/`，然后拼接 `/chat/completions`（`AIClient.swift:108-110`）。
- **证据**（`decode_test.out` + `e2e.out`）：
  - `https://api.deepseek.com` → `https://api.deepseek.com/chat/completions`：DeepSeek 两种路径都支持，**正常**。
  - `http://localhost:11434`（Ollama 不带 /v1）→ `/chat/completions` → **404**。
  - `.../v1/chat/completions`（粘贴完整地址）→ `/v1/chat/completions/chat/completions` → **404**。
  - 没有 scheme（`127.0.0.1:18765/ok/v1`）→ `Invalid AI base URL.`；`" api.openai.com/v1 "` 会生成一个没有 scheme 的相对 URL，URLSession 报 unsupported URL。
  - 含空格 → badURL；空字符串 → `/chat/completions`。
  - 末尾多斜杠能正确处理。
- **修复建议**：先剥掉末尾的 `/chat/completions`；没有 scheme 时补 `https://`（localhost 和私网地址补 `http://`）；常见主机（`localhost:11434`、`ollama.com`、`api.deepseek.com` 等）缺少版本段时补 `/v1`（参考 Netcatty `ollamaCompatBaseUrl.ts`）。设置页实时预览最终的 endpoint，并提供“测试连接”按钮（GET `/models` 或最小请求）。

#### D-06｜P1｜本地 `LocalSession.execute` 可卡死、不可取消、退出码不准（可疑点 9）
- **根因**（`TerminalSession.swift:475-495`）：
  - `readDataToEndOfFile()`（`:490`）要等到**所有**持有管道写端的进程都退出。超时 killer 只在 `p.isRunning` 时 terminate shell（`:488`），后台子进程（`cmd &`、`nohup`、守护进程）一直持有管道，读取就无限期阻塞，同时占住一个协作线程池线程。
  - `Task.detached`（`:478`）不继承取消，“停止”对正在运行的命令无效。
  - `terminationStatus` 不区分 `.exit` 和 `.uncaughtSignal`（`:493`），被 SIGTERM 杀掉时报告为 `exit 15`，也不说明是超时。
  - 输出按 UTF-8 解码（`:493`），忽略会话设置的字符集；输出全部留在内存中，没有上限（`request.output` 全量保存，只有发给模型的部分截断到 12 000 字符，见 `AIAgentModel.swift:168`）。
  - `currentDirectory` 指向不存在的路径时，整个命令失败而不是回退（`:477`、`:482`）。
  - 用 `-lc` 启动登录 shell（`:481`），每次都会加载 profile，较慢，也可能输出 motd 等噪声。
- **证据**：`local_exec.out`（超时缩短为 3 s）：
  - `5 后台子进程 (sleep 6 &)；shell 立即退出 用时 6.08s exit=0`：超过 3 s 超时仍然阻塞，直到孙进程退出。
  - `3 前台长命令 sleep 6 用时 3.19s exit=15 输出=`：信号退出被当作退出码 15。
  - `7 Task 取消（1 s 后 cancel）对 sleep 4 无效 用时 3.18s`：取消无效。
  - `8 cwd ... 抛错：The file “a b” doesn’t exist.`
  - `10 非 UTF-8 输出（GBK 字节） 输出=���`
  - `6 cat（stdin=/dev/null）0.02s`：stdin 重定向有效，读 stdin 的命令不会卡死。
- **修复建议**：用 `posix_spawn` 创建新进程组（`setpgid`），超时或取消时 `killpg`；用 `readabilityHandler` 异步读取，并设输出上限；超时后无论 shell 是否已退出都关闭读端；用 `withTaskCancellationHandler` 把取消转换为 killpg；返回 `{exitCode, signal, timedOut}`；按会话字符集解码；cwd 无效时回退到 HOME；考虑用 `-c` 加显式 PATH，代替 `-lc`。

#### D-07｜P1｜SSH `execute` 无超时、取消后通道泄漏、编码与退出码问题（可疑点 9）
- **根因**（`SSHSession.swift:170-188`）：
  - 没有超时。`tail -f`、`ping`、`journalctl -f` 这类命令会让循环永远等待；exec 通道没有 PTY，`sudo` 要求输入密码时直接失败。
  - Citadel 的 `_executeCommandStream` 没有设置 `onTermination`（`Vendor/Citadel/Sources/Citadel/TTY/Client/TTY.swift:273-306`，`grep onTermination` 无结果）。Task 取消或截断 `break`（`:182`）之后，迭代结束了，但**远端通道不会关闭，命令继续在服务器上运行**。
  - `exitCode` 默认为 0（`:175`）。只有非 0 exit-status 才会通过 `CommandFailed` 传回；被信号终止、被取消或被截断时都报告 `exit 0`。
  - `String(buffer: b)` 逐块解码（`:180`），多字节 UTF-8 在块边界会被切坏；没有使用会话字符集；stdout 和 stderr 混在一起，不加区分。
  - 未连接时抛出 `"Session is not connected"`，该文案没有本地化（`:172`）。
- **证据**：静态审查；Citadel 源码引用如上。本机没有可用的测试 SSH 服务器，所以没有做远端实测，但取消语义已通过 `cancel.out` 和 AsyncThrowingStream 的语义推断确认。
- **修复建议**：用 `executeCommandPair` 或底层 channel，自行持有 `Channel`，超时或取消时 `channel.close()`；为 stdout/stderr 分别维护 `ByteBuffer` 累积器，最后统一解码；监听 exit-signal；返回 `timedOut`、`truncated` 和 `signal`。

#### D-08｜P1｜“键入到终端”走广播通道，可能把 AI 命令发到所有广播标签页（可疑点 12）
- **根因**：`.typeIntoTerminal` 调用 `session.send(command + "\r")`（`AIAgentModel.swift:159`）→ `terminalView.send(data:)`（`TerminalSession.swift:116-118`）→ SwiftTerm 的 `inputSender` → `terminalDelegate.send(source:data:)`（`.build/checkouts/SwiftTerm/.../AppleTerminalView.swift:1495-1497`）→ `TerminalSession.send(source:data:)`，开启广播时会投递给 `broadcastTargets`（`TerminalSession.swift:331-336`）。
- **证据**：代码路径静态追踪（未做 GUI 实测）。
- **修复建议**：AI 键入改用 `deliverInput(_:)`，只发给本会话，不参与广播；卡片上显示目标会话。

#### D-09｜P1｜命令审批安全性不足：回车默认批准、无危险命令拦截（可疑点 12）
- **根因**：`Button("Run") … .keyboardShortcut(.defaultAction)`（`AIAgentPanel.swift:122`）。焦点不在输入框时，按回车就会批准执行。同时存在多张 pending 卡片时，有多个 defaultAction，行为不确定。代码中没有危险命令黑名单，也没有二次确认（Netcatty 有 `infrastructure/ai/cattyAgent/safety.ts` + `lib/commandBlocklist.json`）。
- **证据**：静态审查；Netcatty 对照文件存在。
- **修复建议**：去掉 `.defaultAction`，或者只在卡片获得焦点时启用；接入危险命令黑名单（`rm -rf /`、`mkfs`、`dd of=/dev/…`、`:(){ :|:& };:`、`shutdown` 等），命中时强制二次确认；卡片上醒目显示目标主机。

#### D-10｜P1｜总是发送 tools、无降级；assistant 可能发出非法的 `content:null`（可疑点 10）
- **根因**：
  - `tools` 和 `tool_choice: "auto"` 无条件发送（`AIClient.swift:118-123`）。不支持工具的模型（Ollama 的 gemma2 等、部分推理模型）会直接 400，没有“纯聊天”降级。
  - `encode` 总是写 `content`（`:46`）。**user/system/tool 消息在当前代码路径中 content 都不为 nil**，所以不会输出 null，这一半**否认**。但当模型回复 `content:null` 且没有 tool_calls 时（D3：安全拦截、`finish_reason=length`），这条 assistant 消息仍然被追加到 history（`AIAgentModel.swift:122`），下一轮就发出 `{"role":"assistant","content":null}`。按 OpenAI 规范，只有带 tool_calls 时 content 才可以为 null，部分严格实现会拒绝这条消息。
- **证据**：`e2e.out` 场景 7：`⚠︎ AI request failed (400): {"error": {"message": "registry.ollama.ai/library/gemma2:latest does not support tools", ...}}`；`decode_test.out` 编码段最后一行 `{"content":null,"role":"assistant"}`；`requests.log` 显示每个请求都带 `tools` 和 `tool_choice: auto`。
- **修复建议**：识别出“不支持 tools”的 400 后，自动去掉 tools 重试一次并给出提示，或在设置中增加“模型支持工具调用”开关；编码时 content 为 nil 且没有 tool_calls 的情况下写 `""`；空回复不进入 history，并显示 `finish_reason`（length → “回答被截断”，content_filter → “被安全策略拦截”）。

#### D-11｜P1｜错误信息不可诊断；取消请求显示 “⚠︎ cancelled”（可疑点 12）
- **根因**：解码错误只显示系统文案（见 D-01）。“停止”在网络请求进行中时，URLSession 抛的是 `URLError(.cancelled)`（-999），不是 `CancellationError`，`catch is CancellationError`（`AIAgentModel.swift:133`）接不住，于是界面追加一条 “⚠︎ cancelled”。HTTP 错误体截取 400 字符（`AIClient.swift:67`）尚可。
- **证据**：`cancel.out`：`非 CancellationError：NSURLError code=-999 → … ⚠︎ cancelled （1.07s）`。
- **修复建议**：同时捕获 `URLError.cancelled`；错误分类（网络、鉴权 401/403、限流 429、上下文过长、解码）后给出本地化提示和建议，参考 Netcatty `errorClassifier.ts`。

#### D-12｜P1｜Markdown 只渲染行内语法，多行代码块被压成一行（可疑点 12）
- **根因**：`AttributedString(markdown:, interpretedSyntax: .inlineOnlyPreservingWhitespace)`（`AIAgentPanel.swift:89`）。三反引号代码块会被当作行内代码 span，换行折叠成空格，语言标识也混进内容；标题、列表、表格符号原样显示。改用 `.full` 也不行：SwiftUI `Text` 不画块级结构，段落会粘在一起。
- **证据**：`decode_test.out` Markdown 段：```` ```bash\ndu -sh /var/* | sort -h\n``` ```` 渲染成一行 `bash du -sh /var/* | sort -h `，带等宽样式；`## 磁盘情况`、`- 根分区` 原样显示。
- **修复建议**：自己写一个轻量块级解析器（代码块、标题、列表、引用、表格），代码块用等宽字体加背景，并提供“复制 / 键入到终端”按钮；行内部分继续用 AttributedString。也可以引入 swift-markdown 渲染（属于新依赖，需要评估）。

#### D-13｜P1｜系统提示只在会话首条消息生成，切换终端后上下文与执行目标不一致（可疑点 12）
- **根因**：`systemPrompt()` 只在 `history.isEmpty` 时插入（`AIAgentModel.swift:84`），而工具执行时读取的是**当时的** `app.activeSession`（`:143`、`:149`）。用户中途切换标签页后，模型仍认为自己在主机 A 上，命令实际却在 B 上执行（卡片上显示了 target，但很容易被忽略）。`currentDirectory` 是原始 OSC 7 URL（`file://host/path`），直接拼进提示词（`:103`）。
- **证据**：静态审查。
- **修复建议**：每轮请求前更新 system 消息中的环境段落，或在 tool 结果里附带 `target`；会话开始时绑定目标会话，切换时提示用户；OSC 7 先转成 path。

### P2

#### D-14｜P2｜`apiKey` 计算属性：不可观察、无负缓存、拒绝授权后会反复弹窗、无法清除（可疑点 4）
- **根因**：
  - `AIAgentModel.apiKey` 是计算属性，直接读写 `app.vault.secrets`（`AIAgentModel.swift:54-57`），不属于 `@Observable` 跟踪的存储属性，所以保存 Key 后 inspector 面板里 `ai.apiKey.isEmpty`（`AIAgentPanel.swift:21`）**不会刷新**，要等其他被观察的状态变化才更新。设置页因为 `apiKey = ""` 修改了 `@ViewState`，会顺带重绘，所以设置页本身**会**刷新。
  - `KeychainSecretStore.get` **只缓存命中结果**（`SecretStore.swift:59-72`）。没有配置 Key（Ollama 场景）、或者用户在授权弹窗中点了“拒绝”时，每次 body 求值都会在主线程同步调用 `SecItemCopyMatching`。前一种情况每次约 0.09 ms，开销可以接受；后一种情况在 ad-hoc 重签后 ACL 不匹配，可能**反复弹出钥匙串授权窗口**，并阻塞主线程。
  - “Save API Key” 在输入为空时禁用（`SettingsViews.swift:459`），用户无法删除已保存的 Key。
- **证据**：`keychain_miss.out`：`读取 200 次未配置的 ai.apiKey：实际访问钥匙串 200 次，总耗时 18.8 ms`（使用虚构 service，未触碰真实密钥）。授权弹窗没有实测，以免影响用户钥匙串。
- **修复建议**：在 `AIAgentModel` 中增加可观察的 `hasApiKey: Bool`（启动时读取一次，保存或删除时更新），view 不再直接读 Key；SecretStore 增加负缓存（记录 `errSecItemNotFound` 和用户拒绝的结果）；设置页增加“删除 Key”按钮。

#### D-15｜P2｜“未配置”判断只对 openai.com 要求 Key，且依赖不可观察的值（可疑点 5）
- **根因**：`!ai.isConfigured || ai.apiKey.isEmpty && app.settings.aiBaseURL.contains("openai.com")`（`AIAgentPanel.swift:21`）。`&&` 的优先级高于 `||`，所以运算顺序符合原意。问题在于：
  1. `aiBaseURL` 和 `aiModel` 有非空默认值（`TerminalAppearance.swift:254-255`），`isConfigured` 实际上恒为 true（`AIAgentModel.swift:59`，也不 trim 空白）；
  2. DeepSeek、Moonshot、OpenRouter、Gemini 等需要 Key 的服务没有被拦截，用户要等到发送后才看到 401；
  3. 依赖 D-14 中不可观察的 `apiKey`。
- **证据**：静态审查。
- **修复建议**：改为“需要 Key 的提供商预设”（预设表中带 `requiresKey`），或者只在 401 后提示；条件中的值全部基于可观察状态；`isConfigured` 先 trim。

#### D-16｜P2｜`@ObservationIgnored lazy var ai` 对刷新的影响——**否认存在问题**（可疑点 6）
- **结论**：`ai` 是一个不会变的引用，`@ObservationIgnored` 只是不跟踪“引用本身”。`AIAgentModel` 是 `@Observable`，body 中读取 `ai.items`、`ai.isRunning`、`ai.draft` 时会建立跟踪；`CommandRequest` 也是 `@Observable`，`CommandCard` 读取 `request.state` 和 `request.output` 时同样会被跟踪。`lazy` 必须配合 `@ObservationIgnored` 才能通过 `@Observable` 宏，写法正确。唯一不刷新的是 D-14 中的计算属性 `apiKey`。
- **证据**：`AppModel.swift:80`、`AIAgentModel.swift:9-29,46-48`、`AIAgentPanel.swift:9-63`；严格并发构建没有 AIAgentModel/AIAgentPanel 相关警告。
- **修复建议**：不需要改；如果想更直观，可以改成在 `init` 中构造的 `let ai`。

#### D-17｜P2｜`read_terminal` 会破坏用户当前的选区
- **根因**：`allLines()` 先 `selectAll()` 再 `getSelection()`，只有原来**没有**选区时才 `selectNone()`（`TerminalSession.swift:185-192`）。如果用户原本选中了一段文字，调用之后选区会变成“全选”。
- **证据**：静态审查。
- **修复建议**：直接通过 `terminal.getLine(row:)` / buffer API 读取文本，不再借用选区。

#### D-18｜P2｜history 无上限、无上下文压缩
- **根因**：`history` 只增不减；每条 tool 结果最多 12 000 字符（`AIAgentModel.swift:168`），16 步循环（`:119`）也只是单轮内的限制。长会话最终会触发 `context_length_exceeded`，表现为 400。
- **修复建议**：按 token 估算裁剪旧的 tool 输出，或者做摘要压缩（参考 Netcatty `contextCompaction.ts`），并允许配置单条 tool 输出的上限。

#### D-19｜P2｜Swift 6 并发：`AIClient.tools` 是非 Sendable 的全局状态（可疑点 12）
- **根因**：`public static let tools: [[String: Any]]`（`AIClient.swift:78`）。
- **证据**：`build-strict.log`：`AIClient.swift:78:23: warning: static property 'tools' is not concurrency-safe ... this is an error in the Swift 6 language mode`；`swift6_aiclient.out` 中，Swift 6 模式下这是 error。默认构建（tools-version 5.10）没有警告。
- **修复建议**：改为 `static var tools: [[String: Any]] { … }` 计算属性，或者用 Codable 结构体 / 预序列化的 `Data` 表示工具 schema。

#### D-20｜P2｜本地化缺口（可疑点 12）
- **结论**：AI 面板和设置页的 UI 文案在 `zh-Hans.lproj/Localizable.strings:227-267` 中**基本都有翻译**（Catty Agent、等待批准、键入到终端、AI 请求失败等）。缺口有：`"Not supported"`（`TerminalSession.swift:90`）、`"Session is not connected"`（`SSHSession.swift:172`）这两个硬编码英文 NSError；解码和网络错误使用系统文案，可能是英文；`"⚠︎ cancelled"`。
- **修复建议**：在 `SSHSessionError` 类枚举中统一定义并本地化这些错误。

#### D-21｜P2｜空回复静默结束；`finish_reason` 被忽略
- **根因**：content 为空且没有 tool_calls 时，runLoop 直接 return（`AIAgentModel.swift:123-126`），界面上什么都没有。`Response` 没有解码 `finish_reason`。
- **证据**：`decode_test.out` D3、`e2e.out` 场景 8：`reply(content=nil, tools=[])`，没有任何提示。
- **修复建议**：解码 `finish_reason`，针对 length 和 content_filter 显示提示；空回复显示“模型未返回内容”。

#### D-22｜P2｜自动滚动只跟随条目数量
- **根因**：`.onChange(of: ai.items.count)` 只滚到最后一个 item（`AIAgentPanel.swift:46-48`），不跟随 `ProgressView("progress")`，也不跟随命令输出展开或状态变化。以后加上流式输出，追加文本时也不会滚动。
- **修复建议**：同时监听流式文本长度和 `isRunning`，滚动到底部锚点；用户主动上滚时暂停自动滚动。

#### D-23｜P2｜ATS：打包后的 .app 访问非本地 HTTP 端点可能被拦截（待验证）
- **根因**：`scripts/bundle.sh` 的 Info.plist 中没有 `NSAppTransportSecurity` 配置（只有 `NSLocalNetworkUsageDescription`，见 `:93`）。`http://` 加完整域名的内网网关（如 `http://ai.corp.example/v1`）在 .app 中可能被 ATS 拦截；`localhost`、IP 和 `.local` 通常不受影响。
- **证据**：静态审查，未在打包后的 App 中实测。
- **修复建议**：增加 `NSAllowsArbitraryLoads` 或按域名配置例外，并在设置页说明。

#### D-24｜P2｜AI 无自动化测试
- **根因**：`Tests/CoreChecks/main.swift` 中没有任何 AI 相关检查（`swift run core-checks`：All checks passed，但不覆盖 AI）。
- **修复建议**：把 `/tmp/metcatty-ai-diag/decode_test.swift` 中的样例迁移进 core-checks（`AIClient` 位于 MetcattyCore，可以直接测试），再加入 Base URL 规范化和 reasoning 回传的单元检查。

---

## 3. 已知可疑点逐条结论

| # | 可疑点 | 结论 | 关键证据 | 对应问题 |
|---|---|---|---|---|
| 1 | `AIToolCall.type` 非可选导致缺键失败 | **确认**（`id`、`arguments` 缺失同样失败；`arguments` 为对象时也失败） | decode_test B1–B4；e2e 2/3 | D-01 |
| 2 | 不处理 `reasoning_content` | **确认**（解码时被丢弃；DeepSeek 思考模式 + tools 第二轮 400） | decode_test C1/C2；e2e 5；DeepSeek 官方文档 | D-02 |
| 3 | content 为数组或缺失 | 数组：**确认**失败；缺失或 null：**否认**（可以解码），但 null 且无 tool_calls 时会静默结束，并引出 D-10 的 null 回传问题 | decode_test D1/D2/D3 | D-01/D-10/D-21 |
| 4 | apiKey 计算属性、访问钥匙串、不可观察 | **部分确认**：命中后有缓存，不会每次都访问钥匙串；未命中或被拒绝时每次都访问；面板不刷新；设置页因为 ViewState 会刷新；无法清除 Key | keychain_miss；SecretStore.swift:59-72 | D-14 |
| 5 | “未配置”判断逻辑 | **确认不合理**（运算优先级正确，但默认值使 isConfigured 恒为 true，只拦截 openai.com，且依赖不可观察的值） | AIAgentPanel.swift:21；TerminalAppearance.swift:254-255 | D-15 |
| 6 | `@ObservationIgnored lazy var ai` 影响刷新 | **否认**（items、isRunning 等都能驱动 UI） | 见 D-16 | D-16 |
| 7 | 非流式 + 120 s 超时 | **确认** | AIClient.swift:111；requests.log 中没有 stream | D-04 |
| 8 | stop/reset 时 continuation 重复 resume 或泄漏 | **确认**：泄漏和挂起（多 tool_call 时）、reset 后 continuation 未置 nil、孤儿 tool 消息、runLoop 并发、isRunning 竞态；目前**还没有**发生 double resume 崩溃，原因是 items 被清空 | stop_race 场景 1–3 | D-03 |
| 9 | 本地/SSH execute 可用性 | 基本可用，但**确认**存在多处缺陷：本地后台子进程导致阻塞、不可取消、信号退出码错误、编码问题；SSH 无超时、通道泄漏、exit 0 误报、UTF-8 被切坏。没有活动终端时工具返回清晰的错误字符串（正常）；stdin 为 /dev/null，交互命令不会因为读 stdin 卡死 | local_exec；TTY.swift:273-306 | D-06/D-07 |
| 10 | `content:null` 与 `tool_choice:auto` | user/tool 消息输出 null：**否认**（这些消息的 content 恒非 nil）；assistant 无 tool_calls 时的 null：**确认有风险**；不支持工具的模型 400 且没有降级：**确认** | decode_test 编码段；e2e 7 | D-10 |
| 11 | Base URL 拼接 | **确认**：DeepSeek 不带 /v1 时正常；Ollama 不带 /v1 返回 404；带完整路径时路径重复，返回 404；缺 scheme 时 badURL | decode_test BaseURL 段；e2e 9–12 | D-05 |
| 12 | 其他 | 编译：默认 0 警告，严格模式 1 条（D-19）；本地化基本完整（D-20）；Markdown 代码块被压成一行（D-12）；另外发现 D-08 广播、D-09 回车批准、D-11 取消提示、D-13 上下文过期、D-17 选区、D-18 上下文膨胀、D-21 空回复、D-22 滚动、D-23 ATS、D-24 无测试 | — | 见上 |

---

## 4. 实测记录

所有脚本都在 `/tmp/metcatty-ai-diag/`，一键运行：`sh /tmp/metcatty-ai-diag/run_all.sh`，完整输出在 `run_all.out`（本次运行 EXIT=0，可以复现）。

| 脚本 | 运行方式 | 说明 | 输出文件 |
|---|---|---|---|
| `decode_test.swift` | `swift /tmp/metcatty-ai-diag/decode_test.swift` | 原样复制 `AIToolCall`、`AIMessage`、`Response`，测试 15 种响应、编码、Base URL 拼接和 Markdown 渲染 | `decode_test.out` |
| `stop_race.swift` | `swift /tmp/metcatty-ai-diag/stop_race.swift` | 逐行照搬 runLoop、handle、stop、reset，复现竞态 | `stop_race.out` |
| `local_exec.swift` | `swift /tmp/metcatty-ai-diag/local_exec.swift` | 照搬 `LocalSession.execute`，超时改为 3 s | `local_exec.out` |
| `keychain_miss.swift` | `swift /tmp/metcatty-ai-diag/keychain_miss.swift` | 照搬 `KeychainSecretStore.get`，查询虚构的 service | `keychain_miss.out` |
| `fake_openai.py` + `e2e/main.swift` | 见 run_all.sh（`swiftc <项目原始 AIClient.swift> e2e/main.swift`） | 项目**未修改的** AIClient 对接本地假端点（python3 标准库），请求体记录在 `requests.log` | `e2e.out`、`requests.log` |
| `slow_server.py` + `cancel/main.swift` | 同上 | 请求进行中取消时的错误类型 | `cancel.out` |
| — | `swiftc -swift-version 6 -parse-as-library -typecheck AIClient.swift` | Swift 6 语言模式检查 | `swift6_aiclient.out` |

关键输出摘录：

```text
# decode_test.out
❌ FAIL  B1 tool_calls 缺 type        keyNotFound(type) at choices.Index 0.message.tool_calls.Index 0
        面板实际显示："⚠︎ The data couldn’t be read because it is missing."
❌ FAIL  B2 tool_calls 缺 id          keyNotFound(id) ...
❌ FAIL  B3 arguments 为对象           typeMismatch(String) at ...function.arguments
❌ FAIL  B4 缺 arguments               keyNotFound(arguments) ...
❌ FAIL  D1 content 为数组             typeMismatch(String) at choices.Index 0.message.content
❌ FAIL  E1 role 缺失                  keyNotFound(role) ...
❌ FAIL  E2 HTTP 200 + error 对象      keyNotFound(choices)
✅ C1 DeepSeek reasoning_content → 回传 JSON：{"content":"","role":"assistant","tool_calls":[...]}  （reasoning_content 丢失）
合计：PASS 8 / FAIL 7
"https://api.example.com/v1/chat/completions" → https://api.example.com/v1/chat/completions/chat/completions
"http://localhost:11434" → http://localhost:11434/chat/completions
Markdown: ```bash 代码块 → "bash du -sh /var/* | sort -h "（单行行内代码）

# e2e.out（项目原始 AIClient.swift）
✅ 1 标准 OpenAI（tool_call → 最终回答）
❌ 5 DeepSeek 思考模式 → ⚠︎ AI request failed (400): ... Missing `reasoning_content` field in the assistant message at message index 2 ...
❌ 7 模型不支持 tools → ⚠︎ AI request failed (400): ... does not support tools
❌ 9 Base URL 不带 /v1 → 404 page not found: /chat/completions
❌ 10 完整 /v1/chat/completions → 404 page not found: /ok/v1/chat/completions/chat/completions

# stop_race.out
[stop() 之后] isRunning=false 存活runLoop=1 待审批卡片=["du -sh /var"] history=[system, user, assistant[tool_calls: call_A,call_B], tool[tool_call_id: call_A]]
[reset() 之后] history=[tool[tool_call_id: call_A]]  → 新对话首条消息前是孤儿 tool 消息，且没有 system prompt

# local_exec.out（超时 3 s）
3 前台长命令 sleep 6          用时 3.19s exit=15
5 后台子进程 (sleep 6 &)      用时 6.08s exit=0   ← 超时后仍然阻塞
7 Task 取消对 sleep 4 无效     用时 3.18s

# cancel.out
非 CancellationError：NSURLError code=-999 → ⚠︎ cancelled

# keychain_miss.out
读取 200 次未配置的 ai.apiKey：实际访问钥匙串 200 次，总耗时 18.8 ms
```

### 构建

| 命令 | 结果 |
|---|---|
| `swift build 2>&1 \| tail -50`（工程 .build，增量） | `Build complete!`，只有依赖 BigInt 的 Package.swift 弃用警告 |
| `swift build --scratch-path /tmp/metcatty-ai-diag/build-default`（全量重编译） | 通过，项目源码 **0 条警告**（`default_project_warnings.txt` 为空） |
| `swift build --scratch-path /tmp/metcatty-ai-diag/build-strict -Xswiftc -strict-concurrency=complete` | 通过；项目共 30 条并发警告（`strict_project_warnings.txt`），AI 相关只有 `AIClient.swift:78`。`SSHSession.swift:99/101/195/200` 和 `TerminalSession.swift:395/398` 的 sending 警告与 AI 无关 |
| `swift run core-checks` | All checks passed（不含 AI 检查） |

### 未能实测的部分
- 真实提供商（OpenAI、DeepSeek、Gemini、Kimi、Ollama）：按要求没有调用付费 API。各家行为依据公开文档和社区报错，由假端点模拟。
- GUI 行为（D-08 广播、D-09 回车批准、D-14 授权弹窗、D-22 滚动）：本节点没有 GUI 自动化，结论来自代码路径追踪。
- SSH 远端执行（D-07）：本机没有测试服务器，结论基于 Citadel 源码。

---

## 5. 与 Netcatty 的差距（简述，详细规格由后续节点负责）

Netcatty 的 AI 部分（`/Users/zzz/Desktop/mycode/Netcatty/Netcatty/infrastructure/ai/`、`components/ai/`）远比 Metcatty 完整。主要差距如下：

| 能力 | Netcatty | Metcatty 现状 |
|---|---|---|
| 提供商 | 多提供商预设（openai/anthropic/google/deepseek/ollama/openrouter/custom 等），模型发现（`cattyProviderModels.ts`、`discoveredModelMetadata.ts`），连通性探测（`providerConnectionProbe.ts`） | 单一 OpenAI 兼容端点，手填模型 |
| 流式 | `aiChatStreamingSupport.ts`、`harness/turnDrivers/cattyStreamProcessor.ts` | 非流式 |
| 推理内容 | `cattyReasoning.ts`、`providerContinuation.ts`（回传 reasoning 和 assistant 额外字段） | 直接丢弃（D-02） |
| Base URL 规范化 | `ollamaCompatBaseUrl.ts`、`anthropicCompatBaseUrl.ts` | 无（D-05） |
| 错误处理 | `errorClassifier.ts`、`cattyRequestTooLargeRetry.ts` | 原样显示（D-11） |
| 上下文管理 | `contextCompaction.ts`、`requestPayloadCompression.ts`、会话标题与历史（`AIChatSessionHistoryDrawer`） | 无上限，无历史（D-18） |
| 命令安全 | `cattyAgent/safety.ts` + `lib/commandBlocklist.json` | 只有人工审批（D-09） |
| 执行器 | `cattyAgent/executor.ts`（shell 就绪检测等） | 简单 Process / exec（D-06/07） |
| 其他 | 外部 Agent（Codex/Claude Code 等 managedAgents）、多主机、终端选区 AI 浮层、隐私设置（`AIPrivacySection`）、对话导出 | 无 |
