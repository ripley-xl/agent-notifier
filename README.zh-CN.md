<h1 align="center">
  <img src="logo.png" width="48" height="48" alt="Agent Notifier Logo" valign="middle">&nbsp;
  Agent Notifier
</h1>
<p align="center">
  <b>面向本地和远程 AI 编码 Agent 的 macOS 灵动岛通知工具</b><br>
  <a href="#为什么做-agent-notifier">为什么做</a> •
  <a href="#远程-ssh">远程 SSH</a> •
  <a href="#支持的工具">支持的工具</a> •
  <a href="#从源码构建">构建</a><br>
  <a href="README.md">English</a> | 简体中文
</p>

---

<p align="center">
  <img src="docs/images/notch-panel.png" width="700" alt="Agent Notifier 面板预览">
</p>

## 为什么做 Agent Notifier？

Claude Code、Codex 这类 Agent 往往不只跑在本机。它们可能在 SSH 会话里、tmux 或 zellij 里、远程 Linux 开发机上，或者一台你没盯着看的 Mac mini 上。真正浪费时间的，不是 Agent 慢，而是它等你批准命令、回答问题或做一个小判断时，你没有及时看到。

Agent Notifier 把这条“需要人介入”的链路拉回 Mac。本机灵动岛会显示 Agent 状态、工具调用、权限请求和问题。实时链路可用时，你可以直接在面板里处理；离开面板时，也可以从 macOS 通知里批准、拒绝或直接回复。

## 远程 SSH

远程 SSH 是主路径，不是附加功能。

- 在 **设置 -> Remote** 中添加多台 SSH 主机。
- 已保存的主机可以直接编辑，修改后会保留原 host id、Keychain secret 和会话命名空间；如果主机正在连接，保存后会自动重连。
- 主机字段可以直接粘贴 `ssh anydev`、`ssh -J bastion user@host` 或 `user@host:2222`，也可以一键导入 `~/.ssh/config` 里的明确 `Host` 别名。
- 每台主机可以保存自己的额外 SSH 参数，例如 `-J bastion`、`-F ~/.ssh/config-work` 或 `-o UserKnownHostsFile=...`；安装、健康检查、spool 拉取、远程 prompt 发送和实时隧道都会使用同一组参数。
- 应用会丢弃 `-A` 和 `ForwardAgent` 选项，并在所有 SSH 调用里强制 `ForwardAgent=no`，避免把本机 SSH agent 转发到远端。
- 每台主机都有独立连接状态、auth secret、反向隧道、spool 目录、诊断报告和重连循环。
- 远端会话 key 会按 host id 命名空间化；多台主机复用同一个原始 `session_id` 也不会互相覆盖。
- 权限审批和问题通知也按会话路由；远程通知标题和正文会显示主机名，来自 B 主机的通知动作不会处理 A 主机的等待项。
- 默认传输使用私有 reverse Unix socket，路径放在远端用户和主机隔离的运行目录里。
- 如果远端不支持 Unix stream forwarding，会降级到只绑定远端 `127.0.0.1` 的 reverse TCP。
- 如果实时 forwarding 不可用，但普通 SSH exec 和远端 HOME 仍可写，非阻塞事件会写入远端 spool，再由本机拉回。
- 远端事件进入本机路由前，必须通过 `agent-notifier.remote.v2` 签名信封校验。
- hook 安装后会运行签名 health probe。SSH 进程活着不等于链路健康。
- 远端安装命令由 Python 解码内嵌脚本，不依赖 GNU `base64 -d`。
- 远程 Claude/Codex 空闲会话如果有可靠 tmux/zellij pane 元数据，可以从面板发送新 prompt。

设计和落地状态见 [docs/remote-ssh-transport-design.md](docs/remote-ssh-transport-design.md)。

## 功能特性

- **灵动岛原生 UI**：从 MacBook 刘海处展开，空闲时自动收起。
- **本地和远程 Agent**：用同一个面板监控本机会话和 SSH 主机。
- **支持 13 种 AI 工具**：Claude Code、Codex、Gemini CLI、Cursor、Copilot、Trae/Traecli、Qoder、Factory、CodeBuddy、OpenCode、Kimi Code CLI、Cline、Pi / Oh My Pi。
- **实时状态追踪**：查看活跃会话、工具调用和 AI 回复。
- **权限管理**：直接在面板里批准或拒绝工具权限请求。
- **问题回答**：不用切回终端，也能回答 Agent 问题。
- **通知内交互**：macOS 通知支持批准、始终允许、拒绝和文本回复；多问题会逐题刷新，请求处理完后清掉对应通知。
- **远程 prompt 控制**：向符合条件的远程 tmux/zellij 会话发送新 prompt。
- **逐主机诊断**：每台远程主机都能复制脱敏诊断报告。
- **自动安装 Hook**：为支持的 CLI 工具配置 hooks，并支持修复和版本追踪。
- **iPhone 与 Apple Watch Buddy**：把会话状态同步到灵动岛、锁屏、StandBy 和 Apple Watch。
- **多显示器支持**：支持 MacBook 刘海屏，也支持外接显示器。

## 支持的工具

| | 工具 | 事件 | 跳转 | 状态 |
|:---:|------|------|------|------|
| <img src="docs/images/mascots/claude.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/claude.png" width="16"> Claude Code | 13 | 终端标签页 / 远程 pane | 完整 |
| <img src="docs/images/mascots/codex.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/codex.png" width="16"> Codex | 3 | 终端 / 远程 pane | 基础 |
| <img src="docs/images/mascots/gemini.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/gemini.png" width="16"> Gemini CLI | 6 | 终端 | 完整 |
| <img src="docs/images/mascots/cursor.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/cursor.png" width="16"> Cursor | 10 | IDE | 完整 |
| <img src="docs/images/mascots/trae.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/traecli.png" width="16"> TraeCli | 10 | 终端 | 完整 |
| <img src="docs/images/mascots/qoder.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/qoder.png" width="16"> Qoder | 10 | IDE | 完整 |
| | <img src="Sources/CodeIsland/Resources/cli-icons/copilot.png" width="16"> Copilot | 6 | 终端 | 完整 |
| <img src="docs/images/mascots/factory.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/factory.png" width="16"> Factory | 10 | IDE | 完整 |
| <img src="docs/images/mascots/codebuddy.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/codebuddy.png" width="16"> CodeBuddy | 10 | APP / 终端 | 完整 |
| | <img src="Sources/CodeIsland/Resources/cli-icons/kimi.png" width="16"> Kimi Code CLI | 10 | 终端 | 完整 |
| <img src="docs/images/mascots/opencode.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/opencode.png" width="16"> OpenCode | All | APP / 终端 | 完整 |
| <img src="docs/images/mascots/cline.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/cline.png" width="16"> Cline | 5 | VSCode | 完整 |
| | <img src="Sources/CodeIsland/Resources/cli-icons/pi.png" width="16"> Pi / Oh My Pi | 8 | 终端 | 完整 |

## 安装

这个 fork 暂未发布打包版本。现在请从源码构建。

### 从源码构建

需要 **macOS 14+** 和 **Swift 5.9+**。

```bash
git clone https://github.com/ripley-xl/agent-notifier.git
cd agent-notifier

# 开发构建。SwiftPM 可执行文件名为 agent-notifier。
swift build
./.build/debug/agent-notifier

# 本地 DMG 构建。正式打包产物名为 AgentNotifier.dmg。
BUILD_ARCH=arm64 SKIP_SIGN=1 SKIP_NOTARIZE=1 ./scripts/build-dmg.sh 1.0.29

# 完整测试
swift test
```

## 工作原理

本地路径：

```text
AI 工具 hook
  -> agent-notifier-bridge 或直接插件
  -> 本地 Unix socket
  -> Agent Notifier app
  -> 灵动岛面板 / Buddy 同步
```

远程 SSH 路径：

```text
远程 AI 工具 hook
  -> 签名 agent-notifier.remote.v2 信封
  -> SSH reverse Unix socket 或 TCP loopback
  -> 本机 HookServer
  -> Agent Notifier app
  -> 需要时返回签名阻塞回复
```

Spool 降级路径：

```text
远程 AI 工具 hook
  -> 远端签名 spool 文件
  -> 短生命周期 SSH drain
  -> 本机 HookServer replay
```

## 远程验证

可以用验证脚本测试真实 SSH 主机，而且不会改远端 Agent 配置：

```bash
scripts/validate-remote-ssh.py <ssh-host-or-alias> [更多主机...]

# 单独验证远程 prompt 控制面。脚本会创建临时 tmux/zellij session，结束后清理。
scripts/validate-remote-ssh.py --mode control <ssh-host-or-alias>

# 单独验证阻塞式回复链路。
scripts/validate-remote-ssh.py --mode blocking <ssh-host-or-alias>

# 验证受限 SSH server 预期：full、tcp-only 或 spool-only。
scripts/validate-remote-ssh.py --expect-forwarding tcp-only <ssh-host-or-alias>
scripts/validate-remote-ssh.py --expect-forwarding spool-only <ssh-host-or-alias>

# 在一台基准 SSH 主机上启动临时受限 sshd，并验证 tcp-only 与 spool-only。
scripts/smoke-restricted-sshd.sh <base-ssh-host-or-alias>

# 额外启动打包 App，验证 RemoteManager 在 forwarding 全禁时进入 spool-only 并回放事件。
scripts/smoke-restricted-sshd.sh --app-spool-smoke <base-ssh-host-or-alias>

# 在本机启动临时 macOS sshd，并用打包 App 验证 macOS SSH 链路和临时 SSH 访问中断恢复。
scripts/smoke-local-macos-sshd.sh --iterations 1 --flap-cycles 1

# 在本机启动多个临时 macOS sshd，验证多 SSH 主机并发路径。
scripts/smoke-local-macos-sshd.sh --hosts 2 --iterations 1 --flap-cycles 1

# 验证打包 App 的真实 HookServer 能接收一台或多台远端的 live 事件。
scripts/smoke-remote-app-ssh.sh <ssh-host-or-alias> [更多主机...]

# 多轮 App 长跑 smoke。每轮都会验证 health、live 事件、阻塞审批和问题回答。
scripts/smoke-remote-app-ssh.sh --iterations 5 <ssh-host-or-alias> [更多主机...]

# 反复断开并重建 SSH reverse socket，验证 pending 清理、spool 回放和恢复。
scripts/smoke-remote-app-ssh.sh --flap-cycles 3 <ssh-host-or-alias> [更多主机...]

# 多轮 GUI smoke。保存每次审批和问答卡片截图，并校验真实 App surface。
scripts/smoke-remote-app-ssh.sh --iterations 2 --snapshot-dir .build/gui-smoke <ssh-host-or-alias> [更多主机...]

# SSH-first 长跑验收。每轮都会跑 packaged-app smoke，保存日志、manifest、报告和截图。
scripts/soak-remote-ssh.sh --rounds 6 --interval 300 <ssh-host-or-alias> [更多主机...]

# 扫描 SSH config 或指定 alias，找非 loopback 远程 Mac 候选。
scripts/probe-ssh-aliases.py --output-dir .build/ssh-alias-probe --require-remote-mac
scripts/probe-ssh-aliases.py --json <ssh-host-or-alias> [更多主机...]

# 只审计 SSH 主机事实，不启动打包 App。适合确认候选主机能进入 soak 门禁。
scripts/soak-remote-ssh.sh --facts-only <ssh-host-or-alias> [更多主机...]

# 强制独立远程 Mac 验收。至少一台非 loopback SSH 目标必须报告 uname -s 为 Darwin。
scripts/soak-remote-ssh.sh \
  --rounds 1 \
  --require-remote-mac \
  <mac-ssh-host-or-alias> [更多主机...]

# 强制真实睡眠/唤醒验收。远程主机健康后会暂停，让你在 live SSH 连接中睡眠并唤醒。
scripts/soak-remote-ssh.sh \
  --rounds 1 \
  --sleep-wake-pause 300 \
  --require-sleep-wake \
  <ssh-host-or-alias> [更多主机...]

# 强制真实 VPN/网络中断验收。down 后新 SSH 必须失败，up 后必须恢复。
scripts/soak-remote-ssh.sh \
  --rounds 3 \
  --require-outage \
  --outage-down '<断开 VPN 或网络的本机命令>' \
  --outage-up '<恢复 VPN 或网络的本机命令>' \
  <ssh-host-or-alias> [更多主机...]

# 审计一组报告是否覆盖发布前证据门禁。
scripts/audit-remote-ssh-evidence.py \
  --require-multi-host \
  --require-remote-mac \
  --require-sleep-wake \
  --require-outage \
  .build/remote-ssh-soak-*

# 完整 SSH-first 发布门禁。额外要求 GUI snapshot 和当前 schema 的 evidence.json。
scripts/audit-remote-ssh-evidence.py \
  --preset ssh-first-release \
  .build/remote-ssh-soak-*

# 给 validator 或 packaged-app smoke 传额外 SSH 参数，例如临时 known_hosts 或跳板机。
scripts/validate-remote-ssh.py --ssh-arg=-o --ssh-arg=UserKnownHostsFile=/tmp/known_hosts <ssh-host-or-alias>
scripts/smoke-remote-app-ssh.sh --ssh-arg=-o --ssh-arg=UserKnownHostsFile=/tmp/known_hosts <ssh-host-or-alias>
```

脚本会把当前 remote hook 上传到远端临时 `/tmp` 目录，把 `HOME` 指到临时目录，结束时删除这些文件。它会验证：

- SSH reverse Unix socket；
- reverse TCP loopback fallback；
- signed spool record 写入、回放和本机验签。
- permission/question 阻塞事件在 Unix/TCP 实时通道里的签名回复。
- `--mode control` 下的真实 tmux/zellij prompt injection。

一次传入多台主机时，脚本会为每台主机创建独立的远端临时 HOME、runtime id、auth secret、SSH 隧道和 spool 目录。

设置页同样按多主机设计。`Host` 可以是 SSH alias，也可以是粘贴的 `ssh` 命令；Agent Notifier 会解析 `-p`、`-i`、`-J`、`-F` 和 `-o` 等常用参数，并把高级参数作为该主机的额外 SSH 参数保存。保存前会清理 `-A` 和 `ForwardAgent`，历史配置和 smoke 注入参数进入 SSH 命令前也会再清理一次。安装、health probe、spool drain 和远程控制这类短 SSH exec 会加 `ClearAllForwardings=yes`，避免用户 SSH config 里的 `LocalForward`、`RemoteForward` 或 `DynamicForward` 干扰管理面。点击 **导入 ~/.ssh/config** 时，只会导入明确的 `Host` 别名，跳过 `Host *` 和通配符段；导入后仍保留 alias，让 OpenSSH 继续读取用户自己的 ProxyJump、ProxyCommand 和其他高级配置。

`--expect-forwarding full` 是默认值，要求 reverse Unix socket 和 reverse TCP 都可用。`tcp-only` 要求 Unix stream forwarding 失败，但 TCP fallback 可用；阻塞回复只跑 TCP 通道。`spool-only` 要求两种 live forwarding 都失败，只验证非阻塞 spool，因为 spool 没有实时审批或问答返回路径。App 进入 spool-only 时不再要求已创建 live endpoint；只要 SSH exec 能安装 hook，远端 hook 就会用按 host id 派生出的默认 socket 路径，发送失败后写入 spool。

`scripts/smoke-restricted-sshd.sh` 会在基准 SSH 主机上启动两个临时 OpenSSH `sshd`：一个禁用 Unix stream forwarding、保留 TCP forwarding；另一个同时禁用 Unix stream forwarding 和 TCP forwarding。脚本通过 ProxyJump 进入这两个临时 server，再调用 validator 验证 `tcp-only` 和 `spool-only` profile。加上 `--app-spool-smoke` 后，脚本还会启动打包 App，让 App 内 RemoteManager 连接 forwarding 全禁的临时 sshd，确认它进入 spool-only、安装远端 hook、拉回默认 spool 目录里的事件并 ack。它只写临时 `/tmp` 目录，结束后会杀掉临时 `sshd` 并删除文件。

`scripts/smoke-local-macos-sshd.sh` 会在本机启动一个或多个临时 macOS `sshd`，每个实例使用独立端口、host key、client key、`authorized_keys` 和临时 SSH `Host` alias。它不会开启系统 Remote Login，不会改 `~/.ssh/config`，也不需要 `sudo`。脚本随后调用打包 App smoke，验证 macOS `sshd` 作为远端时，App 内 RemoteManager、SSH reverse Unix socket、签名 health probe、live 事件、阻塞审批、AskUserQuestion、spool 回放和 tunnel 重连恢复都能跑通。脚本还会临时撤掉指定 host 的 `authorized_keys`，让 App 按 host id 断开 tunnel，确认状态进入 unhealthy；恢复授权后触发唤醒重连，并等待健康检查重新通过。传入 `--hosts N` 时，它会在同一个 App 进程里同时连接并验证 N 台本机临时 SSH 主机。

`scripts/smoke-remote-app-ssh.sh` 会启动打包后的 `Agent Notifier.app`，通过 App 内 RemoteManager 添加临时 SSH 主机、发起连接、触发唤醒恢复并清理；一次传入多台主机时，这段真实协调器 smoke 会同时添加、连接并验证多台主机。脚本也会为每台主机临时写入独立 Keychain secret，建立 SSH reverse Unix socket，并验证远端签名 health probe、非阻塞事件、阻塞权限请求和 AskUserQuestion 能进入真实 App HookServer。`--ssh-arg` 会传给脚本自己的 SSH 命令，也会在 smoke 模式下传给 App 内 RemoteManager，适合临时 known_hosts、跳板机、临时 SSH config 和非标准 SSH 参数。`--manager-spool-only` 只跑 App 内 RemoteManager 的 spool-only 路径：它要求 host 进入 `transport_mode=spool`，再从远端默认 spool 目录拉回事件并确认 session 出现在 AppState。阻塞 smoke 会走 AppState 的批准和回答路径，远端 hook 会验签并解包回复。`--iterations N` 会在同一个 App 进程和同一组 SSH 隧道上重复验证这些路径。`--flap-cycles N` 会反复杀掉并重建 reverse socket，每轮都验证 pending 权限清理、断线期间 spool 回放，以及恢复后的 health、live 事件、阻塞审批和问题回答。`--sleep-wake-pause SECONDS` 会在所有远程主机健康后暂停，保持打包 App 和 live SSH 隧道运行，便于在真实连接中睡眠并唤醒。传入 `--snapshot-dir` 时，脚本会在每次阻塞审批和问题等待期间保存真实 AppKit 窗口 PNG，并要求 surface 分别是 `approvalCard` 和 `questionCard`，同时检查截图不是空画面。一次传入多台主机时，脚本会同时保持多条 reverse socket，再逐台验证签名事件、GUI 卡片和重连恢复。它会清理本机 Keychain item 和远端临时目录。

`scripts/probe-ssh-aliases.py` 会读取 `~/.ssh/config` 的明确 `Host` 别名，或扫描命令行传入的主机。它只做短 SSH 探测，不改远端环境；输出会标明 SSH 解析目标、是否 loopback、远端 `uname`、macOS 版本和是否属于远程 Mac 候选。`--require-remote-mac` 会在找不到非 loopback Darwin 主机时返回非零状态。

`scripts/soak-remote-ssh.sh` 是 SSH-first 长跑验收编排器。它会先记录每台主机的 preflight 和 `host-facts.tsv`，再按轮次调用 packaged App smoke，并把 `manifest.txt`、每步 log、`summary.tsv`、`report.md`、`evidence.json` 和截图归档到 `.build/remote-ssh-soak-*`。Markdown 报告适合人工阅读；`evidence.json` 适合发布门禁和 CI 审计。报告会列出每台主机的 SSH 解析目标、远端 hostname、`uname`、macOS 版本和是否属于远程 Mac 候选。`--facts-only` 只生成主机事实报告和远程 Mac 门禁结果，不启动 validator、打包 App 或 `pmset`，适合先审计 SSH alias。加上 `--require-remote-mac` 后，至少一台非 loopback SSH 目标必须报告 `uname -s=Darwin`；`localhost`、`127.x` 和 `::1` 即使报告 Darwin 也不算通过。`--sleep-wake-pause SECONDS` 会把暂停窗口传给 packaged App smoke；配合 `--require-sleep-wake` 时，本机 `pmset` 必须在本次运行开始后出现真实 `Sleep` 与 `Wake` 或 `DarkWake` 事件，否则报告失败。传入 `--outage-down` 和 `--outage-up` 时，它会把这两个命令交给 packaged App smoke，在指定 host 上验证真实 VPN/网络中断后的 unhealthy、恢复和唤醒重连；down 后脚本会立即发起新的 SSH 探测并要求失败，up 后再要求新的 SSH 探测恢复，避免把空操作当成真实中断。加上 `--require-outage` 后，如果没有传入 down/up 命令，脚本会直接失败。脚本只按 `pmset` 事件类型字段判断，不会把 “Wake Lock” 这类 assertion 噪声当成唤醒。

`scripts/audit-remote-ssh-evidence.py` 会读取一组 soak report 目录，优先使用 `evidence.json`，旧报告则回退到 `manifest.txt`、`host-facts.tsv`、`summary.tsv` 和 smoke log。它会汇总多主机、远程 Mac、真实 sleep/wake、真实 outage 和 GUI snapshot 覆盖情况。`--preset ssh-first-release` 会一次打开发布门禁，并要求每份输入报告都有当前 schema 的 `evidence.json`。缺少某类证据时，脚本会以非零状态退出，并在 `next_steps` 里给出该跑的采集命令。

## 设置

Agent Notifier 包含这些设置：

- **General**：语言、登录时启动、显示器选择。
- **Behavior**：自动隐藏、智能抑制、会话清理。
- **Remote**：SSH 主机、连接/断开、传输模式、健康状态、诊断报告。
- **Hooks**：CLI hook 安装状态、重新安装、卸载。
- **Appearance**：面板高度、字体大小、AI 回复行数。
- **Sound**：可选音效。
- **Buddy**：伴随设备同步。
- **About**：版本信息和诊断导出。

## 当前状态

这个 fork 正在从 CodeIsland 迁移到 Agent Notifier。用户可见方向是 SSH-first 远程 Agent 通知。SwiftPM package、App target、core module、可执行文件、bundle 名、DMG 打包脚本、Sparkle feed 元数据、公开文档、伴随端可见的 Mac 名称和本地 bridge 安装路径已使用 Agent Notifier 命名。旧 `codeisland` helper 路径和伴随端发现服务名仍保留兼容层，已安装的旧 hook 和旧伴随端在迁移期间还能继续工作。

当前实现已经用自动化测试覆盖本地事件路径、远端签名信封、reverse TCP fallback、spool 记录、health probe、远程诊断和错误分类、tmux/zellij prompt 控制，以及远端主机断开时的 pending approval/question 安全清理。传输验证脚本已在真实 Linux SSH 主机上跑通 Unix socket、TCP fallback、signed spool record、Unix/TCP 下的 permission/question 阻塞签名回复，以及 tmux/zellij prompt injection；`tcp-only` 和 `spool-only` 受限 OpenSSH profile 也已通过临时 sshd smoke。`--app-spool-smoke` 已在 `anydev` 跑通：打包 App 的 RemoteManager 能在 forwarding 全禁时进入 spool-only，安装远端 hook，拉回默认 spool 目录里的事件并 ack。远端事件路由只读取内存 remote secret，不在 HookServer 主线程同步查 Keychain。远端安装命令已改为由 Python 解码内嵌脚本，不依赖 GNU `base64 -d`。短 SSH exec 已禁用用户 SSH config 里的自动 forwarding，避免管理面被既有 `RemoteForward` 干扰。打包 App smoke 已跑通 App 内 RemoteManager 临时主机添加、连接、唤醒重连和移除；也已用两个并发 SSH host id 验证 RemoteManager 能在同一个 App 进程里同时添加、连接、健康检查、唤醒重连并清理多条远程主机链路。`scripts/smoke-remote-app-ssh.sh --iterations 1 --flap-cycles 1 anydev cvm` 已用两台不同真实 Linux 主机验证同一个 App 进程里的并发链路：两台主机都完成签名 health/live、阻塞审批、AskUserQuestion、pending 清理、断线 spool 回放和 tunnel 重建恢复。真实 SSH reverse Unix socket 下的签名 health probe、live 非阻塞事件、阻塞权限批准、AskUserQuestion 回答、多轮长跑、反复 tunnel flap、pending 权限请求期间 SSH 隧道断开后的清理、断线期间非阻塞 spool backlog 回放到真实 HookServer，以及同一 host 重建隧道后的链路恢复都已通过。macOS `sshd` 链路已通过本机临时 sshd 和打包 App smoke 验证，并覆盖临时撤销 SSH 授权后的 unhealthy 状态和恢复后的健康检查；`--hosts 2` 已验证同一个 App 进程能同时连接两台本机临时 macOS SSH 主机。本机真实 macOS 系统 `sshd` 的不同账号 loopback alias 也已通过 packaged App smoke，覆盖 RemoteManager 连接、签名 health/live、阻塞审批、AskUserQuestion、spool 回放和 tunnel 重建恢复。自动化 GUI snapshot smoke 已验证权限审批和 AskUserQuestion 会显示真实卡片，而不是停留在折叠列表。系统通知交互已覆盖多会话测试：通知动作会先按 `sessionId` 定位等待项，再批准、拒绝或回复，避免跨远程主机误操作；多问题 AskUserQuestion 会按未回答项刷新系统通知；Codex app-server 的 `requestUserInput` 也会触发系统通知，请求解决后会清掉对应通知。App 收到 macOS 唤醒通知后，会主动恢复 `autoConnect` 远程主机。`scripts/soak-remote-ssh.sh` 已提供长跑报告编排，可归档远程 Mac、真实睡眠/VPN/网络中断样本；它已在真实 Linux SSH 主机上生成带 validator、两轮 packaged App smoke、两轮 tunnel flap 和 12 张 GUI snapshot 的通过报告，也已在 `anydev` + `cvm` 两台真实 Linux 主机上生成带 `host-facts.tsv` 的通过报告，覆盖同一 App 进程里的双主机 health/live、阻塞审批、AskUserQuestion、pending 清理、spool 回放和 tunnel 重建恢复。`--sleep-wake-pause` 短暂停 smoke 已在 `anydev` 通过，证明健康连接暂停点不会破坏唤醒重连和后续完整事件路径；真实物理睡眠样本仍需加 `--require-sleep-wake` 生成报告。`--require-outage` 现在要求 down 后新 SSH 探测失败、up 后新 SSH 探测恢复；`--outage-down true --outage-up true` 负向样本已按预期失败。`--require-remote-mac` 负向样本已证明 Linux 主机和 `127.0.0.1` Darwin loopback 都不会被算作远程 Mac 候选。另一台真实远程 Mac、真实睡眠唤醒和真实 VPN/网络断开长跑仍在验证中。

## 致谢

Agent Notifier fork 自 [wxtsky/CodeIsland](https://github.com/wxtsky/CodeIsland)，并在此基础上开发 SSH-first 远程能力。CodeIsland 受 [@farouqaldori](https://github.com/farouqaldori) 的 [claude-island](https://github.com/farouqaldori/claude-island) 启发。

## Star History

<a href="https://www.star-history.com/?repos=ripley-xl%2Fagent-notifier&type=date&legend=bottom-right">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&legend=top-left" />
 </picture>
</a>

## 许可证

MIT 许可证。详见 [LICENSE](LICENSE)。
