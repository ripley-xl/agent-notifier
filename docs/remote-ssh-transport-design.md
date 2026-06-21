# 远程 SSH 传输设计

状态：已采纳
决策：方案 B，分层 SSH-first 协调器

## 当前落地状态（2026-06-21）

第一阶段底座已落地，实时通道已支持 Unix socket 和 TCP fallback。spool 降级和控制面也已有基础闭环：

- `RemoteManager` 仍以 `host.id` 作为状态边界。连接状态、安装状态、重连任务、远端 socket 路径和远端 auth secret 都按主机隔离，因此可以同时管理多个 SSH 远程主机。
- `RemoteInstaller.prepareRemoteSocketPath` 已改为在远端创建私有运行目录，并校验 owner、权限和 socket 路径长度。失败时直接标记该主机连接失败，不再退回共享 socket。
- `SSHForwarder` 已使用 `StreamLocalBindMask=0177`，远端 socket 只对远端登录用户开放。
- 远端安装脚本已写入 `~/.agent-notifier/hosts/<host-id>/auth.json`，文件权限为 `0600`，父目录为 `0700`。hook 命令不携带 secret。
- 本机 remote secret 已按 host id 存入 macOS Keychain，`RemoteManager` 只保留内存缓存。删除远程主机时会同步删除对应 Keychain item。
- 远端事件路由只读取内存里的 remote secret。Keychain 只用于连接、诊断和显式预热路径，避免 HookServer 在主线程处理远端事件时被 Keychain I/O 卡住。
- 远端配置命令已改为由 Python 解码内嵌脚本，不依赖 GNU `base64 -d`，避免 Linux 和 macOS 的 `base64` 参数差异影响安装。
- 本地 hook 主 bridge 已改为 `~/.agent-notifier/agent-notifier-bridge`。安装器仍写入 `~/.codeisland/codeisland-bridge` 和 `~/.codeisland/codeisland-hook.sh` 兼容 wrapper，旧配置不会在迁移期间直接失效。
- DMG 构建脚本、Sparkle appcast 脚本和当前 feed 元数据已切到 Agent Notifier 命名。新发布包应输出 `AgentNotifier.dmg`，旧 CodeIsland release 条目不会出现在这个 fork 的 appcast 中。
- 伴随端可见的 Mac peer 名和 BLE 广播名已切到 Agent Notifier。Multipeer 底层 service type 暂时保留 `codeisland`，避免尚未迁移的 iPhone/Watch companion 无法发现 Mac。
- `HookServer` 已支持签名 health probe。远端 hook 的 `--health` 请求用 HMAC-SHA256 签名，本机先验签再回复。
- 普通远程事件已使用 `agent-notifier.remote.v2` 签名信封。本机先验签、查 replay cache，再进入事件路由。阻塞回复也会签回给远端 hook。
- `SSHForwarder` 会先尝试 reverse Unix socket。若远端不支持 Unix stream forwarding，会启动本机 TCP-to-Unix bridge，并改用只绑定远端 `127.0.0.1` 的 reverse TCP fallback。
- 远端 hook 和 OpenCode 插件已支持 `CODEISLAND_TCP_ENDPOINT`。TCP fallback 仍走同一套签名信封和同一条本机 `HookServer` 路由。
- 远端 hook 在非阻塞事件投递失败时，会把同一个签名信封原子写入 `~/.agent-notifier/spool/<runtime-id>`。
- `RemoteSpoolDrainer` 通过短生命周期 SSH exec 拉取 spool 记录，再把签名信封投回本机 `HookServer`。投递成功后，它才 ack 并删除远端记录。
- `RemoteManager` 在实时转发失败后，会用普通 SSH 安装 hook、进入 spool 模式并定期 drain；实时通道恢复后，会停止 spool 轮询并清空 backlog。
- `RemoteControlRunner` 已支持通过短生命周期 SSH exec 向远端 tmux 或 zellij pane 注入新 prompt。tmux 走 `load-buffer`/`paste-buffer`，zellij 走带 pane id 的 `write-chars`/`write`。
- 管理 SSH、stale socket 清理、Unix tunnel 和 TCP fallback 默认都设置 `ForwardAgent=no`，不会转发本机 SSH agent。用户粘贴的 `ssh -A`、`-o ForwardAgent=...`、历史配置里的 `ForwardAgent` 和 smoke 注入参数都会在进入 SSH 命令前清理掉。安装、health probe、spool drain 和远程控制这类短 SSH exec 还会设置 `ClearAllForwardings=yes`，避免用户 SSH config 里的 `LocalForward`、`RemoteForward` 或 `DynamicForward` 干扰管理面。
- 远程 idle session 卡片已有紧凑输入行。只有远程 Claude/Codex session 且已有 tmux/zellij pane 元数据时才显示。
- 设置页已按主机显示传输模式：Unix socket、TCP fallback、spool、连接中、断开或失败。每台主机都可以复制一份脱敏诊断报告，报告不包含 remote secret、私钥完整路径或 `SSH_AUTH_SOCK` 完整路径；常见 SSH、forwarding、health probe 和 spool 失败会带上错误分类、可能原因和下一步建议。
- 设置页已支持粘贴 `ssh` 命令、导入 `~/.ssh/config` 明确 `Host` 别名，以及按主机保存额外 SSH 参数。额外参数会进入安装、health probe、spool drain、远程 prompt 控制和实时 tunnel 的同一组 SSH 调用；开启 agent forwarding 的参数会被忽略；诊断报告只显示参数数量，不输出具体内容。
- 连接成功后会运行签名 health probe。只有远端 hook 发出 HMAC 签名探针、本机验签并返回匹配 host id 后，设置页才显示健康检查通过。
- 远端事件进入本机会话表前，会把原始 `session_id` 命名空间化为 `remote:<hostId>:<sessionId>`；不同 SSH 主机复用同一个 provider session id 时也不会覆盖。
- 远端主机断开时，应用会按 host id 移除对应 session，并把该主机下等待中的 PermissionRequest 和 AskUserQuestion 安全返回 deny；其他远端主机的等待项不受影响。
- macOS 系统通知已接入权限审批、AskUserQuestion 和 Codex app-server `requestUserInput`。远程通知的标题和正文都会显示主机名。通知 payload 带 `sessionId`，动作处理前会先把对应等待项移到队首，再执行允许、始终允许、拒绝、回复或跳过；来自一台远端主机的通知不会处理另一台主机的等待项。多问题 AskUserQuestion 会显示当前未回答项，并在部分回答后刷新到下一题。请求在面板、快捷键、Buddy、终端或 Codex 自身处理完成后，应用会移除对应系统通知，避免留下过期入口。
- macOS 唤醒后，应用会延迟 2 秒主动恢复 `autoConnect` 远程主机，避免睡眠后长时间等待旧 backoff。
- 打包 App smoke 已通过控制面驱动 App 内 RemoteManager 添加临时 SSH 主机、连接、触发唤醒恢复、断开并移除，覆盖真实协调器路径。一次传入多台 SSH 主机时，脚本会让 RemoteManager 在同一个 App 进程里同时添加、连接、健康检查、唤醒重连并清理多条远程主机链路。
- 打包 App smoke 已支持 `--ssh-arg`，并会在 smoke 模式下把额外 SSH 参数传给 App 内 RemoteManager。这样可以用临时 known_hosts、临时 SSH config、跳板机或非标准 SSH 参数验证真实 App 路径，不必改用户的默认 SSH 配置。
- 打包 App smoke 已支持 `--manager-spool-only`。该模式只验证 App 内 RemoteManager 的 spool 降级：host 必须进入 `transport_mode=spool`，App 再通过短生命周期 SSH exec 拉回远端默认 spool 目录里的事件，并确认本机会话表收到该事件。
- `scripts/smoke-local-macos-sshd.sh` 已支持在本机启动一个或多个临时 macOS `sshd`，不启用系统 Remote Login、不改 `~/.ssh/config`，再调用打包 App smoke 验证 macOS `sshd` 作为远端时的完整事件、阻塞回复、spool 回放、重连恢复、多主机并发和临时 SSH 访问中断恢复路径。本机真实 macOS 系统 `sshd` 的不同账号 loopback alias 也已通过 packaged App smoke；这证明真实 macOS `sshd`/账号环境可用，但不等同于另一台远程 Mac。
- `scripts/probe-ssh-aliases.py` 已加入远程 Mac 候选探测。它会读取 `~/.ssh/config` 的明确 `Host` 别名，或探测命令行传入的主机；每个结果都会记录 SSH 解析目标、loopback 状态、连接状态、远端 hostname、`uname`、macOS 版本和远程 Mac 候选状态。`--require-remote-mac` 会在找不到非 loopback Darwin 主机时返回非零状态。当前 SSH config 探测报告显示 13 个明确 alias 中没有远程 Mac 候选；`curosr_mac` 报告 Darwin，但 SSH target 是 `127.0.0.1`，因此不满足远程 Mac 门禁。
- `scripts/soak-remote-ssh.sh` 已加入 SSH-first 长跑验收入口。它会记录主机 preflight 和 `host-facts.tsv`，按轮次调用 packaged App smoke，归档 `manifest.txt`、逐步 log、`summary.tsv`、`report.md`、`evidence.json` 和 GUI snapshot；报告会列出每台主机的 SSH 解析目标、远端 hostname、`uname`、macOS 版本和远程 Mac 候选状态。`evidence.json` 使用 `agent-notifier.remote-ssh-soak.evidence.v1` schema，包含运行参数、主机事实、步骤结果和证据覆盖布尔值。`--facts-only` 只生成主机事实报告和远程 Mac 门禁结果，不启动 validator、打包 App 或 `pmset`，适合先审计 SSH alias。`--require-remote-mac` 要求至少一台非 loopback SSH 目标报告 `uname -s=Darwin`，不会把 `localhost`、`127.x` 或 `::1` 算作另一台 Mac。`--sleep-wake-pause SECONDS` 会在 packaged App smoke 确认所有远程主机健康后暂停，保持 App 和 live SSH 隧道运行，方便在真实连接中睡眠并唤醒；`--require-sleep-wake` 会要求本次运行开始后，本机 `pmset` 出现真实 `Sleep` 与 `Wake` 或 `DarkWake` 事件，不把 “Wake Lock” assertion 当成唤醒。显式传入 `--outage-down` / `--outage-up` 时，可把真实 VPN 或网络中断纳入同一份报告；down 后新的 SSH 探测必须失败，up 后新的 SSH 探测必须恢复，避免空操作冒充真实中断。`--require-outage` 会把缺少 down/up 命令视为失败。它已在真实 Linux SSH 主机上生成通过报告：包含 validator、两轮 packaged App smoke、每轮两次 tunnel flap、12 张 approval/question GUI snapshot 和 pmset 日志。`scripts/soak-remote-ssh.sh --skip-validator --rounds 1 --iterations 1 --flap-cycles 1 --no-snapshots anydev cvm` 已生成双 Linux 主机通过报告，`host-facts.tsv` 记录两台主机都是非 loopback Linux，packaged App smoke 则覆盖同一 App 进程里的双主机 health/live、阻塞审批、AskUserQuestion、pending 清理、spool 回放和 tunnel 重建恢复。`scripts/smoke-remote-app-ssh.sh --sleep-wake-pause 0.1 anydev` 已验证健康连接暂停点不会破坏唤醒重连和后续完整事件路径；真实物理睡眠样本仍需加 `--require-sleep-wake` 跑完整报告。`--outage-down true --outage-up true` 负向样本已证明空操作不能通过真实 outage 门禁。`--facts-only --require-remote-mac curosr_mac` 已证明 `127.0.0.1` Darwin loopback 不会被算作远程 Mac 候选。
- `scripts/audit-remote-ssh-evidence.py` 会读取一组 soak report 目录，优先使用 `evidence.json`，旧报告则回退到 `manifest.txt`、`host-facts.tsv`、`summary.tsv` 和 packaged App smoke log。它会汇总多主机、远程 Mac、真实 sleep/wake、真实 outage 和 GUI snapshot 证据覆盖，适合做发布前最后一道机器审计；缺少指定门禁时直接返回非零状态，并在 `next_steps` 给出下一条采集命令。`--preset ssh-first-release` 会一次打开完整发布门禁，并要求每份输入报告都有当前 schema 的 `evidence.json`。
- `scripts/validate-remote-ssh.py` 支持一次传入多台 SSH 主机，并为每台主机创建独立的远端临时 HOME、runtime id、auth secret、SSH 隧道和 spool 目录。`--expect-forwarding` 可声明 `full`、`tcp-only` 或 `spool-only`，用于验证受限 SSH server 是否走到预期 fallback。App 进入 spool-only 时不要求已创建 live endpoint；只要 SSH exec 能安装 hook，远端 hook 会使用按 host id 派生出的默认 socket 路径，发送失败后写入 spool。`scripts/validate-remote-ssh.py anydev` 已在真实 Linux SSH 主机上跑通 reverse Unix socket、reverse TCP loopback fallback、signed spool record，以及 Unix/TCP 下的 permission/question 阻塞签名回复。`scripts/smoke-restricted-sshd.sh anydev` 已在 `anydev` 上启动临时 OpenSSH `sshd`，验证 `tcp-only` 和 `spool-only` 两类受限 forwarding profile。`scripts/smoke-restricted-sshd.sh --app-spool-smoke anydev` 已验证打包 App 的 RemoteManager 能在 forwarding 全禁时进入 spool-only，安装 hook，拉回默认 spool 目录里的事件并 ack。`scripts/validate-remote-ssh.py --mode control anydev` 已用临时 tmux/zellij session 跑通真实 prompt injection。`scripts/smoke-remote-app-ssh.sh anydev` 已跑通打包 App 的真实 `HookServer`：远端签名 health probe、live 非阻塞事件、阻塞权限请求和 AskUserQuestion 都能通过真实 SSH reverse Unix socket 进入 App；批准和回答会经 AppState 返回，远端 hook 会验签并解包回复。`scripts/smoke-remote-app-ssh.sh --iterations 1 --flap-cycles 1 anydev cvm` 已用两台不同真实 Linux 主机验证同一个 App 进程里的并发远程链路：两台主机都完成签名 health/live、阻塞审批、AskUserQuestion、pending 清理、断线 spool 回放和 tunnel 重建恢复。`scripts/smoke-remote-app-ssh.sh --iterations 5 anydev anydev` 已在同一个 App 进程和同一组 SSH 隧道上重复验证这些路径。`scripts/smoke-remote-app-ssh.sh --flap-cycles 2 anydev` 已连续两轮杀掉并重建同一条 reverse socket，每轮都验证 pending 清理、spool 回放、health、live 事件和阻塞回复。`scripts/smoke-remote-app-ssh.sh --iterations 2 --snapshot-dir .build/gui-smoke-multi anydev anydev` 已用两个并发远程 host id 验证同一个 App `HookServer` 可同时接收多条远程主机链路，并为每条链路返回阻塞权限批准、问题回答、pending 断线清理和 tunnel 重启恢复结果；GUI snapshot 同时要求权限审批处于 `approvalCard`、AskUserQuestion 处于 `questionCard`，并检查截图不是空画面。
- `scripts/smoke-local-macos-sshd.sh --iterations 1 --flap-cycles 1` 已在本机 macOS 临时 `sshd` 上跑通打包 App 路径：RemoteManager 添加、连接、模拟唤醒重连、断开和移除临时主机；真实 `HookServer` 接收签名 health probe、live 事件、阻塞权限请求和 AskUserQuestion；断线期间 pending 清理、spool 回放和同一条 reverse socket 重建后的恢复也已通过。脚本还会临时撤销 `authorized_keys`，让 App 按 host id drop tunnel，确认状态进入 unhealthy；恢复授权后触发唤醒重连，并等待健康检查重新通过。`scripts/smoke-local-macos-sshd.sh --hosts 2 --iterations 1 --flap-cycles 1` 已验证同一个 App 进程能同时连接两台本机临时 macOS SSH 主机，并分别完成 health、live 事件、阻塞审批、AskUserQuestion、pending 清理、spool 回放和 tunnel 重建恢复。

验证边界：

- 打包 App 远程 smoke、多轮 App 长跑 smoke、反复 tunnel flap、断线期间 spool backlog 回放、live 健康连接中的 sleep/wake 暂停窗口、outage down/up 新 SSH 探测门禁和自动化 GUI snapshot smoke 已完成。Spool 模式只保留非阻塞事件，不支持实时审批或 agent 提问。真实 Linux SSH 主机已有 report-backed soak 样本；真实远程 Mac、真实睡眠/VPN 样本应继续使用 `scripts/soak-remote-ssh.sh --require-remote-mac`、`--require-sleep-wake --sleep-wake-pause ...` 或 `--require-outage` 归档，让缺少真实样本的运行直接失败，避免只留下零散终端输出。
- 远端配置命令已有本地执行测试，能规避 Linux/macOS `base64` 参数差异；macOS `sshd` 链路已通过本机临时 sshd smoke，并覆盖多主机并发、临时撤销 SSH 授权后的失效和恢复。本机真实 macOS 系统 sshd 的不同账号 loopback alias 也已通过 packaged App smoke。`--require-remote-mac` 已能把 Linux 和 `127.0.0.1` Darwin loopback 样本挡在门外，但另一台真实远程 Mac、真实睡眠唤醒、真实 VPN/网络断开和更长时间人工可视化长跑样本仍待验证。
- 失败诊断已接入复制报告，后续仍需结合长跑继续补真实故障样本。

## 目标

Agent Notifier 必须把 SSH 当成远程场景的主路径。用户可以在远程 Linux 或 macOS 主机上运行 Claude Code、Codex 或其他受支持的 agent。本机 Mac 应能收到状态、工具审批和 agent 提问，并在灵动岛界面里直接处理需要人工介入的请求。

设计优先使用普通 SSH 访问。它要适应 NAT、常见跳板机和一部分受限 SSH 环境。若主机只能降级运行，应用必须明确说明能力边界。

## 决策

采用分层协调器，拆成四个平面：

1. 事件平面：实时 hook 事件和阻塞式回复。
2. 管理平面：SSH 探测、安装、修复和诊断。
3. 降级平面：实时转发不可用时，尽力保留非阻塞事件。
4. 控制平面：向已确认的远程 pane 发送新 prompt。

事件主通道使用加固版 SSH reverse Unix socket。若远端禁用 Unix stream forwarding，但允许 TCP forwarding，协调器可降级到 reverse TCP loopback。若所有实时转发都不可用，应用进入 spool 降级模式，只保留非阻塞事件。

主动输入单独设计。它走本机发起的 SSH 命令和远端 tmux 或 zellij 适配器，不复用事件 socket。

## 非目标

V1 不提供云 relay、root daemon、launchd/systemd 服务，也不安装常驻远端 sidecar。V1 不写 raw PTY。它不承诺防住同一远端 Unix 用户下的恶意代码；如果 same-UID 恶意代码在威胁模型内，任何存放在该账号下的 token 都不够安全。

## 传输模式

### 实时 Unix Socket

这是默认模式。

流程：

```text
remote hook -> remote Unix socket -> ssh -R -> local HookServer -> UI -> 同连接返回回复
```

远端 socket 必须放在私有运行目录：

```text
$XDG_RUNTIME_DIR/agent-notifier/<host-id>/events.sock
```

如果 `XDG_RUNTIME_DIR` 缺失或不安全，使用：

```text
/tmp/agent-notifier-<uid>-<host-id>/events.sock
```

规则：

- 父目录权限为 `0700`。
- 父目录 owner 是远端 uid。
- socket 路径必须符合平台 Unix socket 长度限制。
- 不降级到共享 `/tmp/codeisland.sock`。
- SSH 使用 `StreamLocalBindMask=0177` 或更严格的权限。
- 清理 stale socket 前，必须确认目标在私有运行目录下。

### 实时 TCP Loopback

当 Unix stream forwarding 不可用，但 TCP forwarding 可用时，使用这个实时 fallback。

流程：

```text
remote hook -> 127.0.0.1:<remote-port> -> ssh -R -> local loopback adapter -> HookServer
```

规则：

- 远端只绑定 loopback。
- 不要求 `GatewayPorts`。
- 使用与 Unix 模式相同的签名信封。
- 端口不是秘密，只作为连接地址。
- UI 显示为 `Live via TCP fallback`。

### Spool 降级模式

当普通 SSH 命令可用，但实时转发不可用时，使用 spool 降级模式。

流程：

```text
remote hook -> signed spool file -> local SSH drain -> local HookServer
```

规则：

- spool 目录为 `~/.agent-notifier/spool/<runtime-id>`，权限 `0700`。
- 文件权限为 `0600`。
- 写入必须原子化。
- 每条记录保存 `agent-notifier.remote.v2` 签名信封。
- 记录包含 id、时间戳、source、session id 和事件类型。
- 本机通过 SSH exec 拉取记录，重新投给本机 `HookServer`。只有本机投递成功后，才 ack 远端记录。

Spool 模式不支持实时审批或 agent 提问。权限和问题卡片必须显示过期或不可用状态，并提示用户回到远端终端处理。

## 管理平面

管理平面始终使用短生命周期 SSH exec。它负责：

- SSH 鉴权探测。
- host key 错误识别。
- 远端 uid 探测。
- Python 可用性检查。
- 运行目录创建和权限检查。
- hook 上传。
- hook 安装、修复和卸载。
- hook 版本和 hash 检查。
- 实时传输健康探测。
- 诊断导出。

管理命令都有超时。它们不发起交互式提问。应用要保留足够的 SSH 错误信息，方便排查配置，同时隐藏 secret 和 token。

## 远程签名协议

远程事件使用 v2 信封。

```json
{
  "protocol": "agent-notifier.remote.v2",
  "payload_b64": "...",
  "auth": {
    "host_id": "...",
    "key_id": "...",
    "direction": "request",
    "ts_ms": 123,
    "nonce": "...",
    "payload_sha256": "...",
    "hmac_sha256": "..."
  }
}
```

回复也必须签名。回复签名绑定原请求 nonce、host id、key id、方向、回复 body hash 和时间戳。

验证必须发生在所有路由之前。应用必须先验证信封，再进入诊断、webhook 转发、plugin 合并、隐藏 plugin 响应、自动批准或 UI 渲染。

Secret 存储规则：

- 本机 secret 存入 macOS Keychain。
- 远端 secret 存入 `~/.agent-notifier/hosts/<host-id>/auth.json`。
- 远端 secret 文件权限为 `0600`，父目录为 `0700`。
- Secret 不出现在 hook 命令、环境变量、进程参数、日志、诊断或 webhook payload 中。

重放防护：

- 每个事件都有 nonce。
- Mac app 按 host 和 key 维护 replay cache。
- 非阻塞事件使用较短的时间窗口。
- 阻塞请求可以等待更久，但初始 nonce 仍只能使用一次。

## 状态机

每个远程主机维护独立状态：

```text
disconnected
  -> sshProbing
  -> installingOrVerifyingHooks
  -> probingUnixSocket
  -> liveUnix
  -> probingTcpLoopback
  -> liveTcp
  -> degradedSpool
  -> reconnecting
  -> failedManualAction
```

只有签名 round trip 成功后，设置页才显示健康检查通过。SSH 进程存活不等于链路可用。

实时传输断开时：

- 非阻塞事件可能丢失，除非 spool 模式可用。
- 等待中的审批和问题在 UI 里变为过期。
- 应用不能自动允许任何请求。
- 重连使用 backoff，并显示下一次尝试时间。

## 控制平面

控制平面处理用户从 Mac 发往远程 agent session 的新 prompt。它与审批和问答分离。

首个控制面阶段只支持 tmux 和 zellij。

流程：

```text
Mac prompt composer -> SSHControlRunner -> remote control script -> tmux/zellij adapter -> remote pane
```

当前实现：

- `RemoteControlTarget` 从 `SessionSnapshot` 提取远端主机和 pane 元数据。
- `RemoteControlRunner` 通过 SSH 执行远端 Python 控制脚本，prompt 请求通过 stdin 传入。
- `RemoteControlManager` 负责从远程 session 找到对应 `RemoteHost`。
- `SessionCard` 在符合条件的远程 idle session 中显示 prompt 输入行。

规则：

- 只有远程 session 可以使用控制面。
- 只支持已识别的 Claude 或 Codex session。
- session 必须处于 idle。
- 应用必须拿到可靠的目标元数据。
- tmux 需要 `TMUX` 和 `TMUX_PANE`。
- zellij 需要 pane id 和 session name。
- 禁用 raw PTY 注入。
- 发送成功只表示文本已送达 pane。agent 是否接受，由后续 hook 事件确认。

Prompt 限制：

- 首个控制面阶段最多接受 16 KB。
- 更大的 prompt 直接拒绝，并给出清晰提示。
- 文本通过 stdin 或 base64 JSON 传输，避免 shell quoting 问题。

## UX 要求

UI 必须表达用户意图，而不是传输细节。

动作分四类：

1. 批准工具权限。
2. 回答 agent 问题。
3. 定位或打开所属 session。
4. 向已知远程 pane 发送新 prompt。

审批和问答 UI 必须区分。`Always` 按钮必须显示作用域。`Dismiss` 必须说明是隐藏、跳过还是拒绝。

灵动岛面板是主界面，macOS 系统通知是辅助入口。审批通知必须提供允许、始终允许和拒绝；问题通知必须提供文本回复和跳过。通知动作不能只处理队首等待项，必须先按 `sessionId` 定位对应请求，避免多 SSH 主机同时等待时误操作。多问题通知必须显示第一条未回答问题，并在部分回答后刷新到下一题。请求解决后，辅助通知必须同步清理；如果同一会话仍有后续等待项，再刷新为下一条通知。

每张可操作卡片必须显示：

- 本地或远程。
- 主机名。
- 项目或 cwd。
- 工具名。
- 短 session id。
- 多个请求等待时的队列位置。
- 投递状态。

远程失败时不能静默无动作。若应用无法跳转到终端，应显示可复制命令或解释原因。

## 安全边界

范围内：

- 同一远端主机上的其他用户。
- socket 意外冲突。
- stale socket。
- 旧事件重放。
- 未认证 socket 伪造事件。
- 主机配置错误。
- shell quoting 问题导致的 prompt injection。

范围外：

- 同一远端 Unix 用户下的恶意代码。
- 被攻陷的 SSH server。
- 被攻陷的 Mac 账号。

禁止的默认行为：

- `StrictHostKeyChecking=no`。
- SSH agent forwarding。
- 公开远端 socket。
- 共享 socket fallback。
- 未认证 reverse TCP。
- secret 出现在 env、args、日志或诊断中。
- 传输失败时自动允许。

## 实现映射

可能涉及的文件：

- `Sources/CodeIsland/RemoteManager.swift`：协调器状态机、重连、健康检查。
- `Sources/CodeIsland/SSHForwarder.swift`：Unix 和 TCP tunnel runner。
- `Sources/CodeIsland/RemoteInstaller.swift`：运行目录、auth 文件、hook 安装。
- `Sources/CodeIsland/HookServer.swift`：路由前验证签名信封。
- `Sources/CodeIsland/Resources/codeisland-remote-hook.py`：v2 签名、健康检查、spool 模式；远端主安装路径为 `~/.agent-notifier/agent-notifier-remote-hook.py`。
- `Sources/CodeIsland/Resources/codeisland-opencode-remote.js`：通过签名 hook path 转发；远端主安装路径为 `~/.agent-notifier/agent-notifier-opencode-remote.js`。
- `Sources/CodeIsland/SettingsView.swift`：分阶段远程状态和诊断入口。
- `Sources/CodeIsland/DiagnosticsExporter.swift`：远程探测历史和脱敏日志。
- `Sources/CodeIsland/RemoteControlRunner.swift`：远程 prompt 控制面。
- `Sources/CodeIsland/InteractiveNotificationCoordinator.swift`：macOS 系统通知分类、动作和文本回复入口。
- `Sources/CodeIsland/AppState.swift`：审批、问答队列和通知动作按 `sessionId` 路由。
- `Sources/CodeIsland/NotchPanelView.swift`：远程 session 卡片里的 prompt 输入行。

新增组件：

- `RemoteTransportCoordinator`。
- `RemoteTransportMode`。
- `RemoteAuthStore`。
- `RemoteHealthProbe`。
- `RemoteSpoolDrain`。
- `RemoteControlManager`。（已落地为 `RemoteControlRunner.swift` 内的管理入口）
- `SSHControlRunner`。（已落地为 `RemoteControlRunner`）

## 发布闸门

自动化测试：

- 完整 `swift test`。
- SSH argument builder 测试。
- SSH 参数必须覆盖默认禁用 agent forwarding，并验证用户额外参数、历史配置和 smoke 参数不能重新开启它。
- runtime path validation 测试。
- HMAC request 和 response 测试。
- replay cache 测试。
- HookServer 在路由前拒绝未签名远程事件。
- 远程 installer script 通过 Python 编译，远端配置命令不依赖平台 `base64` flag。
- 远程 hook script 通过 Python 编译。
- spool record 写入、拉取、ack 和 replay 测试。
- tmux 和 zellij command builder 测试。
- 远端控制脚本通过 fake tmux/zellij 可执行文件的集成测试。
- 远端 session key 必须覆盖同一个 provider session id 出现在不同 host id 时的命名空间隔离。
- 系统通知动作必须覆盖多会话路由：B 会话的允许、拒绝或回复不能处理 A 会话的等待项；远程 permission/question 通知标题必须显示对应主机名。
- 系统通知必须覆盖多问题刷新、请求解决后的清理，以及 Codex app-server `requestUserInput` 的通知入队和解决清理。

手工测试：

- 真实远程 Linux 主机。（transport validator 已在 `anydev` 通过）
- 真实远程 macOS 主机。（本机临时 macOS `sshd` smoke 已通过；本机真实 macOS 系统 `sshd` 的不同账号 loopback alias 已通过；`scripts/probe-ssh-aliases.py --require-remote-mac` 和 `scripts/soak-remote-ssh.sh --require-remote-mac` 已能强制非 loopback Darwin SSH 目标；另一台真实远程 Mac 仍需实机验证）
- 允许 Unix stream forwarding 的主机。
- 禁用 Unix stream forwarding 但允许 TCP forwarding 的主机。（临时 OpenSSH sshd smoke 已在 `anydev` 通过）
- 所有 forwarding 都禁用、只能 spool 的主机。（临时 OpenSSH sshd smoke 已在 `anydev` 通过）
- live session 中睡眠和唤醒。（打包 App 已通过模拟唤醒事件验证 RemoteManager 会重连 `autoConnect` 主机；`--sleep-wake-pause` 已验证可在远程主机健康后暂停并继续完整事件链路；真实睡眠/唤醒长跑需用 `scripts/soak-remote-ssh.sh --require-sleep-wake --sleep-wake-pause ...` 生成报告）
- pending approval 中 SSH reverse 隧道断开，以及断线期间非阻塞 spool backlog 回放到真实 `HookServer`。（单轮和两轮 flap smoke 已在 `anydev` 通过；真实 VPN/网络中断需用 `scripts/soak-remote-ssh.sh --require-outage --outage-down ... --outage-up ...` 生成报告；脚本会要求 down 后新 SSH 探测失败、up 后新 SSH 探测恢复）
- Claude `PermissionRequest`。
- Claude `AskUserQuestion`。
- Codex 远程 permission request。
- 真实 SSH hook 的 permission/question 阻塞签名回复，覆盖 Unix 和 TCP 实时通道。（validator 已在 `anydev` 通过）
- 打包 App 的真实 RemoteManager 添加临时 SSH 主机、连接、触发唤醒恢复、断开并移除；多 host smoke 会在同一个 App 进程中同时添加、连接、健康检查、唤醒重连并清理两条远程主机链路。真实 `HookServer` 接收远端签名 health probe、live 非阻塞事件、阻塞权限请求和 AskUserQuestion，并返回签名批准或回答；pending 权限请求期间 SSH reverse 隧道断开时，AppState 会清理等待项且不返回 allow；断线期间非阻塞事件会写入远端 spool，回放到真实 `HookServer` 后再 ack；随后重建同一条 reverse socket，后续事件和阻塞回复仍可用。（单 host smoke、两个并发 host id smoke、两轮 flap smoke 和 GUI snapshot smoke 已在 `anydev` 通过；本机临时 macOS `sshd` smoke 也已通过，并覆盖两个并发临时 macOS SSH 主机、临时撤销 SSH 授权后的 unhealthy 状态和恢复）
- SSH-first 长跑报告。`scripts/soak-remote-ssh.sh` 会把 validator、packaged App smoke、flap、远程 Mac 门禁、可选真实 outage 命令、本机 sleep/wake 校验和 GUI snapshot 汇总到 `.build/remote-ssh-soak-*`，同时写出给机器读取的 `evidence.json`。这些文件是真实远程 Mac、真实睡眠、VPN/网络断开和长时间可视化样本的标准证据格式。真实 Linux SSH 主机已通过一份包含 validator、两轮 packaged App smoke、每轮两次 tunnel flap 和 12 张 GUI snapshot 的报告；`anydev` + `cvm` 双 Linux 主机也已通过带 `evidence.json` 的双主机 structured soak，证明多 SSH 主机 smoke 能进入同一 App 进程并完成完整链路。远程 Mac、真实睡眠和真实网络中断报告必须加 `--require-remote-mac`、`--require-sleep-wake --sleep-wake-pause ...` 或 `--require-outage`；真实网络中断报告还必须包含 down/up 前后的新 SSH 探测结果。最终发布审计应使用 `scripts/audit-remote-ssh-evidence.py --preset ssh-first-release ...` 汇总所有报告。
- tmux prompt injection。（validator 已在 `anydev` 通过）
- zellij prompt injection。（validator 已在 `anydev` 通过）
- 每类失败后的诊断导出。

## 分期

Phase 1 加固当前 reverse Unix socket path。它包括私有运行目录、严格 socket 权限、签名信封、健康探测和可见的阶段状态。

Phase 2 增加 transport coordinator、reverse TCP fallback 和 degraded spool mode。同时加入每个主机的诊断导出。当前已完成 reverse TCP fallback、spool 基础闭环、逐主机脱敏诊断报告、签名 health probe gate、远端配置命令的 Linux/macOS `base64` 兼容处理，并已在真实 Linux SSH 主机上验证 transport、阻塞签名回复、临时受限 OpenSSH sshd profile、打包 App 内 RemoteManager 连接和唤醒重连、RemoteManager 多主机并发连接、远程 `HookServer` smoke、多轮 App 长跑 smoke、两个并发远程 host id 进入同一个 App `HookServer` 后返回阻塞权限批准和问题回答、GUI snapshot smoke、pending 权限请求期间 SSH 隧道断开后的清理、反复 tunnel flap、断线期间非阻塞 spool backlog 回放、重建同一条 reverse socket 后的恢复，以及本机临时 macOS `sshd` 上的打包 App 路径；本机 macOS `sshd` smoke 还覆盖两个并发临时 SSH 主机、临时撤销 SSH 授权后的 unhealthy 状态和恢复。本机真实 macOS 系统 sshd 的不同账号 loopback alias 也已通过 packaged App smoke。`scripts/soak-remote-ssh.sh` 已提供长跑报告编排，并加入 `--require-remote-mac`、`--require-sleep-wake`、`--sleep-wake-pause` 和 `--require-outage` 实机证据门禁；真实 Linux SSH 主机已有 report-backed soak，`anydev` + `cvm` 双 Linux report-backed soak 已通过，Linux 和 `127.0.0.1` Darwin loopback 负向样本已证明远程 Mac 门禁不会误放，空操作 outage 负向样本也已证明网络中断门禁不会误放。仍需用它采集另一台真实远程 Mac、真实睡眠唤醒、真实 VPN/网络断开和更长时间人工可视化长跑样本。

Phase 3 增加独立控制面，支持 tmux 和 zellij prompt injection。当前已完成核心 runner、卡片输入行、本地 fake tmux/zellij 验证、真实远端 tmux/zellij 验证，以及复制诊断报告里的失败分类。

Phase 4 只有在真实主机数据证明 forwarding 和 spool 仍不够时，才考虑 persistent SSH helper。
