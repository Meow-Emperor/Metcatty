# Metcatty

**Metcatty** 是 [Netcatty](https://github.com/binaricat/Netcatty) 的 macOS 原生重写版：一个 SSH 客户端、终端与 SFTP 工作台。界面用 SwiftUI / AppKit 编写，终端由 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 渲染，SSH 基于 [Citadel](https://github.com/orlandos-nl/Citadel)（SwiftNIO SSH）。整个应用不依赖 Electron，也不使用 WebView。

> 许可证：GPL-3.0-or-later（衍生自 Netcatty，见 `LICENSE`）。

## 功能

| 模块 | 内容 |
| --- | --- |
| 本地终端 | 多标签（侧边栏 Sessions）、任意嵌套的左右或上下分屏，登录 shell，支持 OSC 7 目录追踪与窗口标题 |
| 终端增强 | 输入栏（Compose Bar）、向标签内所有面板广播输入、查找（⌘F / ⌘G）、保存当前屏幕、字号缩放、关键词高亮（正则规则可自定义）、字符编码切换（iconv，GBK / Big5 / Shift_JIS 等）、多行粘贴确认、选中即复制、右键菜单 |
| 会话 | 启动时恢复上次的会话；侧边栏中上下拖动可调整会话顺序，右键可关闭其他 / 下方 / 所有会话；标签可拖出为独立窗口再移回；⌘K 快速连接 / 切换（可直接输入 `user@host:port`）；断线自动重连（2/4/8/16/30 秒退避）；连接日志 |
| 会话日志 | 手动开始 / 停止（右键菜单、工具栏、⌥⌘L），录制时面板右下角显示「● REC」。三种格式：纯文本 `.txt`、原始流 `.log`（保留转义序列）、`.html`（保留颜色，可直接用浏览器打开）。txt / html 按屏幕最终内容渲染：`\r` 覆盖、`ESC[K` 擦除都会生效，vim / less 等全屏程序的画面不写入日志；可为每行加时间戳（仅 txt / html）。日志在后台队列写入，自动重连期间持续记录，关闭面板或退出应用时自动收尾。可打开、在访达中显示、「打开方式…」（记住所选应用）或用系统默认应用打开。默认目录 `~/Documents/Metcatty Logs`，可在 设置 → 终端 → 会话日志 中修改 |
| SSH 认证 | 公钥（OpenSSH 格式的 Ed25519 / ECDSA P-256/384/521 / RSA，含 bcrypt + AES-CTR/CBC/GCM 加密私钥；PEM、PKCS#8；PuTTY `.ppk` v2/v3）。RSA 使用 rsa-sha2-512 签名，兼容默认禁用 SHA-1 的 OpenSSH 8.8+；勾选「旧算法」后回退到 `ssh-rsa`。OpenSSH 用户证书（`*-cert.pub`，Ed25519 / ECDSA）。ssh-agent（`SSH_AUTH_SOCK`，签名在后台线程完成，兼容 1Password、Secretive 等需要确认的 agent）。密码、keyboard-interactive（RFC 4256），可用主机的 TOTP 密钥自动填写验证码。身份（Identity）、分组默认值继承 |
| SSH 连接 | 多级跳板机链、HTTP CONNECT / SOCKS5 代理（支持用户名和密码）、ProxyCommand（`%h` / `%p`）、keepalive@openssh.com 保活（连续 3 次无响应视为断线）、known_hosts（首次信任 TOFU，指纹变化时告警）、启动命令、环境变量、旧算法兼容。连接超时只计网络时间，等待用户输入密码、验证码或确认主机密钥的时间不计入 |
| Vault | 分组树、搜索、置顶、多选连接、主机编辑器、密钥生成与导入（可附带证书）、身份、代码片段（一键发送到当前终端）、Known Hosts 管理 |
| 安全 | 密码、私钥、口令、TOTP 密钥、代理密码和 AI Key 只保存在 **macOS 钥匙串**（service `app.metcatty.vault`）；`vault.json` 不含任何密钥；可选启动时 Touch ID 锁 |
| SFTP | 参照 Netcatty 重写。双栏，每栏可以是本地或任一 SSH 主机。单击选中，⌘ / ⇧ 多选；可点表头排序（文件夹始终置顶）；顶部固定 `..` 行；面包屑路径可编辑；支持筛选和隐藏文件开关。拖拽：两栏之间拖动是复制，拖到同栏文件夹上是移动，可以从 Finder 拖入，本地文件也能拖回 Finder。右键菜单包含：打开、复制到另一侧、复制到会话/主机（代替手动 scp：选一个已打开的会话或主机库里的主机，确认目标目录即可；有现成会话就复用它的连接，否则临时连接、传完断开；服务器之间由源服务器执行 scp 直接发送，数据不经过本机：源服务器用自己的密钥登录目标，或用已保存的目标主机密码，登录前会核对目标的主机密钥；源服务器连不上或登录不了目标时，自动改为经本机中转，并在传输队列里显示原因；新文件保留权限位）、下载、复制路径、重命名、权限 (chmod)、删除、新建文件或文件夹、上传文件或文件夹。传输队列显示速度与进度，可取消和重试。同名冲突时可选：停止、跳过、创建副本、合并、替换，并可应用到剩余冲突。快捷键：↩ 打开，⌫ 上级目录，⌘⌫ 删除，⌘R 刷新，⇧⌘N 新建文件夹 |
| 终端 SFTP 侧栏 | 终端标签工具栏里的「SFTP 侧栏」。它复用终端已有的 SSH 连接，可追随终端当前目录（OSC 7），可「定位路径到终端」，也可一键「启用目录追踪」。窗口较窄时侧栏自动移到终端下方 |
| 端口转发 | 本地 (-L)、远程 (-R)、动态 SOCKS5 (-D)。可设置自动启动；断线后自动重连，每 3 秒一次，最多 5 次；提供全部启动 / 全部停止。规则会随 Netcatty 数据一起导入 |
| 导入 Netcatty | 直接读取 `~/Library/Application Support/netcatty/vault-backups` 里的加密备份（原生解密 Electron safeStorage `v10` 格式和 `enc:v1:` 字段），也支持纯 JSON SyncPayload |
| Catty Agent | 支持 OpenAI / Anthropic / Gemini / Responses 等协议的多家服务商，流式输出。工具：`get_environment`、`terminal_execute`、`terminal_read_context`、`tool_output_read`。命令在你正在看的终端里执行（本地和 SSH 相同），能拿到退出码，可用 ^C 取消；**每条命令都需要用户批准**，也可以选择只键入终端、由你自己回车。危险命令（格式化磁盘、`rm -rf /` 等）直接拦截，高危命令必须鼠标点击批准；发给模型的输出会先打码（密码、令牌、私钥）并裁剪 |
| 软件更新 | 启动后和之后每 24 小时检查一次 GitHub Releases，有新版本时侧边栏底部出现「有新版本」按钮，不弹窗；也可用应用菜单「检查更新…」或 设置 → 通用 手动检查。点「立即更新」后在应用内完成下载、校验（SHA-256、应用标识、版本、架构、签名完整性）、替换和重启；有打开的会话、传输或端口转发时先列出数量，确认后才重启。任何一步失败都保留原来的版本。可跳过某个版本，也可关闭自动检查 |
| 主题 | 由脚本从 Netcatty 生成的 87 套终端配色（`scripts/gen-themes.py`） |
| 语言 | 简体中文 / English，默认跟随系统；可在 设置 → 通用 → 语言 中切换，大部分界面立即生效，其余文字重启后生效。译文在 `Resources/Localization/*.lproj/Localizable.strings` |

## 构建

只需要 Command Line Tools（Swift 6.x，macOS 15+），**不需要 Xcode**：

```bash
swift build                    # 调试构建
swift run Metcatty             # 直接运行（无 .app 外壳）
swift run core-checks          # 核心逻辑检查（模型 / 导入 / 解密 / 持久化）
scripts/bundle.sh              # release 构建并打包为 build/Metcatty.app（ad-hoc 签名）
open build/Metcatty.app
```

`scripts/bundle.sh` 可用环境变量：`METCATTY_VERSION`（版本号，默认 0.1.0）、`METCATTY_FULL_VERSION`（更新器用来比较的完整版本号，可带 `-beta.1`，默认同 `METCATTY_VERSION`）、`METCATTY_OFFICIAL=1`（正式构建标记，只由 CI 设置；没有它的本地构建不会自动检查更新，手动更新会被正式版覆盖）、`METCATTY_BUILD`（构建号）、`METCATTY_ARCHS="arm64 x86_64"`（分别构建后用 lipo 合成通用二进制，默认只构建本机架构）。

## 发布

`.github/workflows/release.yml` 会在 GitHub Actions（macOS runner）上分别构建 Apple 芯片（arm64）和 Intel（x86_64）两个版本的 `Metcatty.app`，各打成一个 dmg（双击打开后按箭头把 Metcatty 拖进「应用程序」），附上 `SHA256SUMS.txt`，再发布到 Releases：

```bash
git tag v0.2.0 && git push origin v0.2.0     # 推送版本 tag 即触发
```

也可以在 Actions → Release → Run workflow 手动运行，填写 tag（不存在时会建在所选分支的最新提交上；已存在的 Release 会替换附件和说明）。带 `-` 的 tag（如 `v0.2.0-beta.1`）发布为预发布版。应用只做了 ad-hoc 签名、没有公证，首次打开可能需要 `xattr -dr com.apple.quarantine /Applications/Metcatty.app`。dmg 由 `scripts/make-dmg.sh` 制作，背景图由 `scripts/dmg-background.swift` 生成。

应用内更新直接读取这些 Releases，所以有几条约定不能改：附件名为 `Metcatty-<版本>-<arm64|x86_64>.dmg`，dmg 根目录是 `Metcatty.app`，包内 `MetcattyVersion` 与 tag 一致，Bundle ID 为 `app.metcatty.Metcatty`。预发布版不会推送给用户；装了 `v0.2.0-beta.1` 的用户会收到 `v0.2.0`。更新窗口显示 Release 说明中「下载哪个？」和「安装」两节以外的内容，更新内容可以在发布后直接编辑到 Release 说明里。

更新器的端到端自测在临时目录里进行，不会动已安装的应用：

```bash
scripts/update-selftest.sh            # 本地服务器 + 替身应用：成功、各种损坏的包、取消、回滚、退出后替换
scripts/update-selftest.sh --github   # 下载并校验线上最新版本（只读）
```

快捷键：⌘T 本地终端 · ⌘N 新主机 · ⌘K 快速连接 · ⌘D 向右分屏 · ⇧⌘D 向下分屏 · ⌘W 关闭面板 · ⇧⌘] / ⇧⌘[ 切换标签 · ⇧⌘R 重连 · ⌘F / ⌘G / ⇧⌘G 查找 · ⌘+ / ⌘- / ⌘0 字号 · ⌥⌘B 广播输入 · ⇧⌘E 输入栏 · ⇧⌘K 清屏 · ⇧⌘S 保存屏幕 · ⌥⌘L 开始 / 停止会话日志 · ⌥⌘I Catty Agent

## 目录结构

```
Sources/
  MetcattyCore/          纯逻辑，无 UI，可测试
    Models.swift           Host / SSHKey / Identity / Snippet / GroupConfig / KnownHost（宽松解码，兼容 Netcatty JSON）
    VaultStore.swift       @Observable 仓库 + vault.json 持久化
    SecretStore.swift      钥匙串存储
    GroupTree.swift        分组树
    NetcattyImporter.swift 备份导入 + Electron safeStorage 解密
    TOTP.swift / KeywordHighlight.swift / TerminalCharset.swift / QuickConnect.swift / ConnectionLog.swift
    SessionLog*.swift / TerminalTextRenderer.swift  会话日志：命名、写入器（后台队列 + 节流快照）、终端文本渲染、HTML 模板
    AIClient.swift         OpenAI 兼容 Chat Completions + tools
  Metcatty/              SwiftUI 应用
    App/       入口、主窗口、侧边栏、设置、快速切换、独立标签窗口、提示框、Touch ID 锁
    Terminal/  会话（本地 / SSH 基类）、分屏树、SwiftTerm 承载视图、主题
    SSH/       SSHConnector（凭据解析、跳板机、代理、known_hosts）、SSHAuth（认证顺序 / KI / TOTP）、
               SSHKeyFormats（OpenSSH / PEM / PPK / 证书）、SSHAgent、SSHTransport（代理 / keepalive）、SSH 会话
    SFTP/      SFTP 模型与双栏视图、传输队列、内置编辑器、外部编辑、拖到 Finder
    PortForwarding/  端口转发
    Update/    应用内更新：检查与下载、校验与替换、更新窗口（版本比较和 Release 解析在 MetcattyCore/Update）
    Vault/     主机、密钥、身份、片段、Known Hosts、导入
    AI/        Catty Agent 模型、面板与设置页
Vendor/
  Citadel/        Citadel 0.12.1（MIT）的修改版：可关闭的登录超时、连接通道钩子、custom 认证委托可多次尝试、KI 转发
  swift-nio-ssh/  swift-nio-ssh（Apache-2.0，Wellz26 0.3.4 分支）的修改版：keyboard-interactive、异步签名（agent）、
                  rsa-sha2 认证算法名、可发送任意全局请求（keepalive）
Tests/CoreChecks/        `swift run core-checks`
scripts/                 bundle.sh、make-dmg.sh、dmg-background.swift、gen-themes.py
.github/workflows/       release.yml（打 tag 自动发布 Releases）
```

被修改的上游文件都在文件头标注了 “Modified for Metcatty”。

## 数据位置

- 主机等非敏感数据：`~/Library/Application Support/Metcatty/vault.json`（权限 0600）
- 敏感数据：钥匙串 → 服务名 `app.metcatty.vault`
- 偏好设置：`UserDefaults`（终端主题、字体、AI 地址与模型、会话日志目录与格式等）
- 会话日志：默认 `~/Documents/Metcatty Logs`（每次开始时可在保存面板中另选位置）

## 与 Command Line Tools 相关的已知限制

macOS 27 SDK 中的 `@State` 是宏，它的插件 `SwiftUIMacros` 只随 Xcode 提供。为此本项目用 `typealias ViewState = SwiftUI.State` 绕开（见 `App/TypeAliases.swift`）。同理，CLT 不带 XCTest 和 Swift Testing 的宏插件，所以测试写成了可执行目标 `core-checks`。安装完整 Xcode 后，这两处都可以改回标准写法。

## 已知限制

- **应用内更新**从包含此功能的版本开始有效；v0.1.5 及更早的版本需要手动安装一次。
- 应用只有 ad-hoc 签名，每个版本的签名都不同，更新后 macOS 可能再次询问钥匙串访问权限，选「始终允许」即可。更新包的可信度来自 HTTPS、GitHub 账号和校验和，没有独立的发布者签名。
- 应用位于没有写权限的文件夹、直接从 dmg 运行或被 macOS 放在临时位置运行（App Translocation）时不能自动替换，更新窗口会引导手动安装。
- **Agent 转发**（`ForwardAgent`）尚未实现：主机编辑器里的开关会保存（与 Netcatty 数据兼容），但连接时不会生效。
- 带口令的 **PPK v3**（Argon2 派生）暂不支持，请用 PuTTYgen 导出为 OpenSSH 格式或 PPK v2；**加密的 PEM** 私钥请用 `ssh-keygen -p -f <key>` 转为 OpenSSH 格式。
- **RSA 用户证书**不支持（swift-nio-ssh 的限制），Ed25519 / ECDSA 证书可用；FIDO（`sk-*`）密钥请通过 ssh-agent 使用。

## 路线图（后续迭代）

- 导入 `~/.ssh/config`
- SSH agent 转发
- Telnet、Mosh、串口
- 云同步（与 Netcatty SyncPayload 格式兼容）
