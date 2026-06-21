<h1 align="center">
  <img src="logo.png" width="48" height="48" alt="Agent Notifier Logo" valign="middle">&nbsp;
  Agent Notifier
</h1>
<p align="center">
  <b>SSH-first macOS notch notifications for local and remote AI coding agents</b><br>
  <a href="#why-agent-notifier">Why</a> •
  <a href="#remote-ssh">Remote SSH</a> •
  <a href="#supported-tools">Supported Tools</a> •
  <a href="#build-from-source">Build</a><br>
  English | <a href="README.zh-CN.md">简体中文</a>
</p>

---

<p align="center">
  <img src="docs/images/notch-panel.png" width="700" alt="Agent Notifier Panel Preview">
</p>

## Why Agent Notifier?

Claude Code, Codex, and similar agents often run somewhere else: in an SSH session, inside tmux or zellij, on a Linux dev box, or on a Mac mini you are not looking at. The expensive miss is not that the agent is slow; it is that it asks for approval, a command decision, or a short answer and waits unnoticed.

Agent Notifier keeps that human-intervention loop on your Mac. It lives in the MacBook notch area, shows agent status in real time, surfaces permission requests and questions, and lets you respond from the panel when the transport supports a live round trip. When you are away from the panel, macOS notifications can approve, deny, or collect a direct text reply.

## Remote SSH

Remote SSH is the primary path, not an afterthought.

- Add multiple SSH hosts from **Settings -> Remote**.
- Edit saved hosts in place. The original host id, Keychain secret, and session namespace are preserved; connected hosts reconnect after saving.
- The host field accepts `ssh anydev`, `ssh -J bastion user@host`, `user@host:2222`, or aliases imported from `~/.ssh/config`.
- Each host can store its own extra SSH options such as `-J bastion`, `-F ~/.ssh/config-work`, or `-o UserKnownHostsFile=...`; install, health checks, spool drain, remote prompt control, and live tunnels all use the same options.
- The app strips `-A` and `ForwardAgent` options and forces `ForwardAgent=no` on every SSH call, so the local SSH agent is not forwarded to remote hosts.
- Each host has isolated connection state, auth secret, reverse tunnel, spool directory, diagnostics, and reconnect loop.
- Remote session keys are namespaced by host id, so multiple hosts can reuse the same raw `session_id` without overwriting each other.
- Approval and question notifications are session-routed; remote notifications show the host name in both title and body, and an action from host B cannot answer a pending request from host A.
- The default transport is a private reverse Unix socket under a per-user, per-host runtime directory.
- If the remote host does not support Unix stream forwarding, Agent Notifier falls back to reverse TCP bound to remote `127.0.0.1`.
- If live forwarding is unavailable but SSH exec and the remote home directory still work, non-blocking events can spool on the remote host and drain back later.
- Remote events use signed `agent-notifier.remote.v2` envelopes before they enter the local event router.
- The app runs a signed health probe after hook installation, so an SSH process merely staying alive is not treated as proof that the event path works.
- Remote install commands decode embedded scripts through Python instead of relying on GNU `base64 -d`.
- Idle remote Claude/Codex sessions can receive a new prompt through tmux or zellij pane injection when reliable pane metadata is available.

See [docs/remote-ssh-transport-design.md](docs/remote-ssh-transport-design.md) for the adopted design and current rollout status.

## Features

- **Notch-native UI** — expands from the MacBook notch and collapses when idle.
- **Local and remote agents** — monitor local sessions and SSH hosts from the same panel.
- **13 AI tools supported** — Claude Code, Codex, Gemini CLI, Cursor, Copilot, Trae/Traecli, Qoder, Factory, CodeBuddy, OpenCode, Kimi Code CLI, Cline, Pi / Oh My Pi.
- **Live status tracking** — see active sessions, tool calls, and AI replies.
- **Permission management** — approve or deny tool permissions directly from the panel.
- **Question answering** — answer agent questions without switching back to the terminal.
- **Interactive notifications** — macOS notifications support allow, always allow, deny, and direct text replies, refresh through multi-question prompts, and clear when the request is resolved.
- **Remote prompt control** — send a new prompt into eligible remote tmux/zellij sessions.
- **Per-host diagnostics** — copy a redacted remote SSH diagnostics report for each configured host.
- **Auto hook install** — configure supported CLI hooks with repair and version tracking.
- **iPhone and Apple Watch Buddy** — mirror session status to Dynamic Island, Lock Screen, StandBy, and Apple Watch.
- **Multi-display support** — works on MacBook notch displays and external monitors.

## Supported Tools

| | Tool | Events | Jump | Status |
|:---:|------|--------|------|--------|
| <img src="docs/images/mascots/claude.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/claude.png" width="16"> Claude Code | 13 | Terminal tab / remote pane | Full |
| <img src="docs/images/mascots/codex.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/codex.png" width="16"> Codex | 3 | Terminal / remote pane | Basic |
| <img src="docs/images/mascots/gemini.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/gemini.png" width="16"> Gemini CLI | 6 | Terminal | Full |
| <img src="docs/images/mascots/cursor.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/cursor.png" width="16"> Cursor | 10 | IDE | Full |
| <img src="docs/images/mascots/trae.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/traecli.png" width="16"> TraeCli | 10 | Terminal | Full |
| <img src="docs/images/mascots/qoder.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/qoder.png" width="16"> Qoder | 10 | IDE | Full |
| | <img src="Sources/CodeIsland/Resources/cli-icons/copilot.png" width="16"> Copilot | 6 | Terminal | Full |
| <img src="docs/images/mascots/factory.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/factory.png" width="16"> Factory | 10 | IDE | Full |
| <img src="docs/images/mascots/codebuddy.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/codebuddy.png" width="16"> CodeBuddy | 10 | App / Terminal | Full |
| | <img src="Sources/CodeIsland/Resources/cli-icons/kimi.png" width="16"> Kimi Code CLI | 10 | Terminal | Full |
| <img src="docs/images/mascots/opencode.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/opencode.png" width="16"> OpenCode | All | App / Terminal | Full |
| <img src="docs/images/mascots/cline.gif" width="28"> | <img src="Sources/CodeIsland/Resources/cli-icons/cline.png" width="16"> Cline | 5 | VSCode | Full |
| | <img src="Sources/CodeIsland/Resources/cli-icons/pi.png" width="16"> Pi / Oh My Pi | 8 | Terminal | Full |

## Installation

Packaged releases are not published yet for this fork. Build from source for now.

### Build from Source

Requires **macOS 14+** and **Swift 5.9+**.

```bash
git clone https://github.com/ripley-xl/agent-notifier.git
cd agent-notifier

# Development build. The SwiftPM executable is named agent-notifier.
swift build
./.build/debug/agent-notifier

# Local DMG build. Packaged releases will use AgentNotifier.dmg.
BUILD_ARCH=arm64 SKIP_SIGN=1 SKIP_NOTARIZE=1 ./scripts/build-dmg.sh 1.0.29

# Full test suite
swift test
```

## How It Works

Local path:

```text
AI tool hook
  -> agent-notifier-bridge or direct plugin
  -> local Unix socket
  -> Agent Notifier app
  -> notch panel / Buddy sync
```

Remote SSH path:

```text
Remote AI tool hook
  -> signed agent-notifier.remote.v2 envelope
  -> reverse Unix socket or TCP loopback over SSH
  -> local HookServer
  -> Agent Notifier app
  -> signed blocking response when needed
```

Spool path:

```text
Remote AI tool hook
  -> signed spool file on remote host
  -> short-lived SSH drain
  -> local HookServer replay
```

## Remote Validation

Use the validation script to test a real SSH host without changing its agent configs:

```bash
scripts/validate-remote-ssh.py <ssh-host-or-alias> [more-hosts...]

# Separately validate remote prompt control. The script creates temporary tmux/zellij sessions and cleans them up.
scripts/validate-remote-ssh.py --mode control <ssh-host-or-alias>

# Separately validate blocking response round trips.
scripts/validate-remote-ssh.py --mode blocking <ssh-host-or-alias>

# Validate constrained SSH server expectations: full, tcp-only, or spool-only.
scripts/validate-remote-ssh.py --expect-forwarding tcp-only <ssh-host-or-alias>
scripts/validate-remote-ssh.py --expect-forwarding spool-only <ssh-host-or-alias>

# Start temporary constrained sshd instances on a base SSH host and validate tcp-only plus spool-only.
scripts/smoke-restricted-sshd.sh <base-ssh-host-or-alias>

# Also launch the packaged app and validate RemoteManager spool-only delivery with all forwarding disabled.
scripts/smoke-restricted-sshd.sh --app-spool-smoke <base-ssh-host-or-alias>

# Start a temporary local macOS sshd and validate the packaged app's macOS SSH path plus SSH access outage recovery.
scripts/smoke-local-macos-sshd.sh --iterations 1 --flap-cycles 1

# Start multiple temporary local macOS sshd instances and validate concurrent SSH hosts.
scripts/smoke-local-macos-sshd.sh --hosts 2 --iterations 1 --flap-cycles 1

# Validate that the packaged app's real HookServer accepts live events from one or more remote hosts.
scripts/smoke-remote-app-ssh.sh <ssh-host-or-alias> [more-hosts...]

# Run repeated packaged-app smoke iterations against the same app process and SSH tunnels.
scripts/smoke-remote-app-ssh.sh --iterations 5 <ssh-host-or-alias> [more-hosts...]

# Repeatedly break and rebuild the SSH reverse socket, validating pending cleanup, spool replay, and recovery.
scripts/smoke-remote-app-ssh.sh --flap-cycles 3 <ssh-host-or-alias> [more-hosts...]

# Run GUI snapshot smoke and verify the real approval/question card surfaces.
scripts/smoke-remote-app-ssh.sh --iterations 2 --snapshot-dir .build/gui-smoke <ssh-host-or-alias> [more-hosts...]

# Run SSH-first soak. Each round runs packaged-app smoke and stores logs, manifest, report, and screenshots.
scripts/soak-remote-ssh.sh --rounds 6 --interval 300 <ssh-host-or-alias> [more-hosts...]

# Probe SSH config or explicit aliases for non-loopback remote Mac candidates.
scripts/probe-ssh-aliases.py --output-dir .build/ssh-alias-probe --require-remote-mac
scripts/probe-ssh-aliases.py --json <ssh-host-or-alias> [more-hosts...]

# Audit SSH host facts only, without launching the packaged app.
scripts/soak-remote-ssh.sh --facts-only <ssh-host-or-alias> [more-hosts...]

# Require a separate remote Mac sample. At least one non-loopback SSH target must report uname -s as Darwin.
scripts/soak-remote-ssh.sh \
  --rounds 1 \
  --require-remote-mac \
  <mac-ssh-host-or-alias> [more-hosts...]

# Require a real local sleep/wake sample while live SSH hosts are healthy.
scripts/soak-remote-ssh.sh \
  --rounds 1 \
  --sleep-wake-pause 300 \
  --require-sleep-wake \
  <ssh-host-or-alias> [more-hosts...]

# Require a real VPN/network outage sample. New SSH must fail after down and recover after up.
scripts/soak-remote-ssh.sh \
  --rounds 3 \
  --require-outage \
  --outage-down '<local command that disconnects VPN or network>' \
  --outage-up '<local command that restores VPN or network>' \
  <ssh-host-or-alias> [more-hosts...]

# Audit collected reports against the release evidence gates.
scripts/audit-remote-ssh-evidence.py \
  --require-multi-host \
  --require-remote-mac \
  --require-sleep-wake \
  --require-outage \
  .build/remote-ssh-soak-*

# Full SSH-first release gate. Also requires GUI snapshots and current-schema evidence.json.
scripts/audit-remote-ssh-evidence.py \
  --preset ssh-first-release \
  .build/remote-ssh-soak-*

# Pass extra SSH arguments, such as temporary known_hosts, jump hosts, or a temp SSH config.
scripts/validate-remote-ssh.py --ssh-arg=-o --ssh-arg=UserKnownHostsFile=/tmp/known_hosts <ssh-host-or-alias>
scripts/smoke-remote-app-ssh.sh --ssh-arg=-o --ssh-arg=UserKnownHostsFile=/tmp/known_hosts <ssh-host-or-alias>
```

The script uploads the current remote hook into a temporary remote `/tmp` directory, points `HOME` at a temporary remote home, and removes the directory when it exits. It validates:

- reverse Unix socket over SSH;
- reverse TCP loopback fallback;
- signed spool record creation and local signature verification.
- signed blocking permission/question replies over Unix and TCP live transports.
- real tmux/zellij prompt injection with `--mode control`.

When multiple hosts are passed, each host gets its own temporary remote home,
runtime id, auth secret, SSH tunnel, and spool directory.

The Settings page follows the same multi-host model. The `Host` field can be an
SSH alias or a pasted `ssh` command; Agent Notifier parses common `-p`, `-i`,
`-J`, `-F`, and `-o` options and stores advanced options on that host. Options
that enable agent forwarding are stripped before saving and stripped again when
SSH commands are built. Short SSH execs for install, health probes, spool
drain, and remote control also set `ClearAllForwardings=yes`, so user SSH config
`LocalForward`, `RemoteForward`, or `DynamicForward` entries do not interfere
with the management plane. Importing
`~/.ssh/config` only imports concrete `Host` aliases and skips wildcard blocks
such as `Host *`; imported records keep the alias so OpenSSH still reads the
user's ProxyJump, ProxyCommand, and other advanced config.

`--expect-forwarding full` is the default and requires both reverse Unix socket
and reverse TCP forwarding to work. `tcp-only` expects Unix stream forwarding to
fail while TCP fallback works; blocking replies run over TCP only. `spool-only`
expects both live forwarding modes to fail and validates non-blocking spool
delivery only, because spool has no live approval or question return path. The
app no longer requires a live endpoint before entering spool-only mode: if SSH
exec can install hooks, the remote hook uses its host-scoped default socket path
and writes spool records after delivery fails.

`scripts/smoke-restricted-sshd.sh` starts two temporary OpenSSH `sshd`
instances on a base SSH host: one with Unix stream forwarding disabled while TCP
forwarding remains enabled, and one with both live forwarding modes disabled. It
then reaches those temporary servers through ProxyJump and runs the validator
against the `tcp-only` and `spool-only` profiles. With `--app-spool-smoke`, it
also launches the packaged app, connects the in-app RemoteManager to the
forwarding-disabled temporary sshd, verifies `transport_mode=spool`, drains the
remote default spool directory, and acknowledges the delivered event. It writes
only temporary `/tmp` state and removes the nested `sshd` instances on exit.

`scripts/smoke-local-macos-sshd.sh` starts one or more temporary macOS `sshd`
instances on local loopback. Each instance gets its own port, host key, client
key, `authorized_keys`, and temporary SSH `Host` alias. It does not enable
system Remote Login, edit `~/.ssh/config`, or require `sudo`. It then runs the
packaged-app smoke against those macOS SSH targets, covering the in-app
RemoteManager, SSH reverse Unix socket, signed health probe, live events,
blocking approval, AskUserQuestion, spool replay, and tunnel reconnect
recovery. It also temporarily removes `authorized_keys` for the selected host,
asks the app to drop that host's tunnel by host id, verifies the host becomes
unhealthy, restores auth, triggers wake reconnect, and waits for health to pass
again. With `--hosts N`, it connects and validates N temporary local SSH hosts
inside the same app process.

`scripts/smoke-remote-app-ssh.sh` launches the packaged `Agent Notifier.app`,
drives the in-app RemoteManager to add, connect, wake-reconnect, disconnect,
and remove temporary SSH hosts, writes an isolated temporary Keychain secret for
each host, opens SSH reverse Unix sockets, and checks that signed remote health
probes, live non-blocking events, blocking permission requests, and
AskUserQuestion prompts reach the real app HookServer. When multiple hosts are
passed, the RemoteManager smoke keeps multiple host records connected in the
same app process before cleanup. `--ssh-arg` is passed to the script's own SSH
commands and, in smoke mode, to the in-app RemoteManager, so the packaged-app
smoke can use temporary known_hosts files, jump hosts, temporary SSH configs,
and other non-default SSH options. `--manager-spool-only` runs only the in-app
RemoteManager spool path: the host must enter `transport_mode=spool`, then the
app drains the remote default spool directory and verifies that the session
appears in AppState. The blocking smoke uses the AppState approval and answer
paths; the remote hook then verifies and unwraps the signed responses.
`--iterations N` repeats those paths against the same app process and SSH tunnel
set. With `--snapshot-dir`, it saves PNG snapshots from the real
AppKit window while each approval or question is pending, requires
`approvalCard` or `questionCard` as the active surface, and rejects blank
screenshots. It also kills the matching SSH reverse tunnel while a permission
request is pending and checks that AppState drains the pending item without
returning an allow response to the remote hook. It then recreates that reverse
socket and validates health, live events, blocking approvals, and
AskUserQuestion again. When multiple hosts are passed, it keeps all reverse
sockets open concurrently before validating each signed event path, GUI card,
and reconnect recovery. It cleans up the local Keychain items and remote temp
directories.

`scripts/probe-ssh-aliases.py` reads concrete `Host` aliases from
`~/.ssh/config`, or probes hosts passed on the command line. It only runs short
SSH probes and does not change the remote environment. The output records the
resolved SSH target, loopback status, remote `uname`, macOS version, and whether
the host is a remote Mac candidate. `--require-remote-mac` exits non-zero when
no non-loopback Darwin host is found.

`scripts/soak-remote-ssh.sh` is the SSH-first soak orchestrator. It records a
preflight and `host-facts.tsv` for each host, runs packaged-app smoke by round,
and writes `manifest.txt`, per-step logs, `summary.tsv`, `report.md`,
`evidence.json`, and screenshots into `.build/remote-ssh-soak-*`. The Markdown
report is for humans; `evidence.json` is for release gates and CI audit. The
report lists each host's SSH target, remote hostname, `uname`, macOS version,
and remote Mac candidate state.
`--facts-only` writes the host facts report and remote Mac gate result without
running the validator, packaged app, or `pmset`, which is useful before a full
soak. With `--require-remote-mac`, at least one non-loopback SSH target must
report `uname -s=Darwin`; `localhost`, `127.x`, and `::1` aliases do not satisfy
that gate even when they report Darwin. `--sleep-wake-pause SECONDS` forwards a
pause window into packaged-app smoke after all remote hosts are healthy, so a
real sleep/wake sample can happen while the app still has live SSH tunnels. With
`--outage-down` and `--outage-up`, it
delegates real VPN/network outage commands to the packaged-app smoke, verifies
that a fresh SSH probe fails after down and succeeds after up, then verifies
unhealthy detection, recovery, and wake reconnect for the selected host.
`--require-outage` makes missing down/up commands a hard failure. The
`--require-sleep-wake` gate checks that local `pmset` shows real `Sleep` and
`Wake` or `DarkWake` events after this soak started; old entries and "Wake Lock"
assertions do not count.

`scripts/audit-remote-ssh-evidence.py` reads collected soak report directories.
It prefers `evidence.json` when present and falls back to `manifest.txt`,
`host-facts.tsv`, `summary.tsv`, and smoke logs for older reports. It summarizes
coverage for multi-host, remote Mac, real sleep/wake, real outage, and GUI
snapshot evidence. `--preset ssh-first-release` enables the full release gate
and requires every input report to include current-schema `evidence.json`. When
evidence is missing, the script exits non-zero and returns `next_steps` with the
collection command to run, so the final release check does not depend on
manually reading Markdown reports.

## Settings

Agent Notifier includes settings for:

- **General** — language, launch at login, display selection.
- **Behavior** — auto-hide, smart suppress, session cleanup.
- **Remote** — SSH hosts, connect/disconnect, transport mode, health status, diagnostics.
- **Hooks** — CLI hook installation status, reinstall, uninstall.
- **Appearance** — panel height, font size, AI reply lines.
- **Sound** — optional sound effects.
- **Buddy** — companion device sync.
- **About** — version info and diagnostics export.

## Current Status

This fork is under active migration from CodeIsland into Agent Notifier. The user-facing direction is SSH-first remote agent notification. The SwiftPM package, app target, core module, executable, bundle name, DMG packaging scripts, Sparkle feed metadata, public docs, companion-visible Mac name, and local bridge install path now use Agent Notifier naming. Existing `codeisland` helper paths and companion discovery service names are still kept as compatibility shims so previously installed hooks and companion clients keep working during migration.

The current implementation has passing automated tests for the local event path, remote signed envelopes, reverse TCP fallback, spool records, health probes, remote diagnostics with failure classification, tmux/zellij prompt control, and safe cleanup of pending approvals/questions when a remote host disconnects. The transport validator has also passed on a real Linux SSH host for Unix socket, TCP fallback, signed spool records, signed blocking permission/question replies over Unix and TCP, and tmux/zellij prompt injection; constrained `tcp-only` and `spool-only` OpenSSH profiles have also passed through temporary nested sshd smoke. `--app-spool-smoke` has passed on `anydev`: the packaged app's RemoteManager enters spool-only mode when forwarding is fully disabled, installs the remote hook, drains the default spool directory, and acknowledges the delivered event. Short SSH execs now disable user-configured automatic forwarding so existing `RemoteForward` settings do not break the management plane. A packaged-app smoke has also passed for in-app RemoteManager add/connect/wake-reconnect/disconnect/remove flows, including two concurrent SSH host ids in the same app process, plus signed health probes, live non-blocking events, blocking permission approvals, AskUserQuestion answers, repeated long-run iterations, pending-permission cleanup after SSH tunnel disconnects, and live-path recovery after recreating the same reverse socket. `scripts/smoke-remote-app-ssh.sh --iterations 1 --flap-cycles 1 anydev cvm` has passed against two distinct real Linux hosts in one app process: both hosts completed signed health/live events, blocking approvals, AskUserQuestion, pending cleanup, spool replay, and tunnel rebuild recovery. The macOS `sshd` path has passed through temporary local macOS sshd plus packaged-app smoke, including temporary SSH auth removal, unhealthy-state detection, recovery after auth restore, and two concurrent local macOS SSH hosts in one app process. A real local macOS system `sshd` loopback alias under a separate account has also passed packaged-app smoke for RemoteManager connection, signed health/live events, blocking approval, AskUserQuestion, spool replay, and tunnel rebuild recovery. Automated GUI snapshot smoke now verifies that approval and AskUserQuestion requests show the real card surfaces instead of staying collapsed. Interactive notification tests cover multi-session routing: notification actions first select the target by `sessionId`, then approve, deny, or reply; multi-question AskUserQuestion prompts refresh to the next unanswered question. Codex app-server `requestUserInput` prompts also schedule system notifications, and resolved requests clear their matching notifications. On macOS wake, the app proactively reconnects `autoConnect` remote hosts. `scripts/soak-remote-ssh.sh` now provides a report-backed soak orchestrator for remote Mac, real sleep, VPN, and network-disconnect samples; it has produced a passing real-Linux report with validator, two packaged-app smoke rounds, two tunnel flaps per round, and 12 GUI snapshots. It has also produced a passing `anydev` + `cvm` real-Linux two-host report with `host-facts.tsv`, covering health/live, blocking approvals, AskUserQuestion, pending cleanup, spool replay, and tunnel rebuild recovery in one app process. A short `--sleep-wake-pause` smoke has passed on `anydev`, proving the live healthy-host pause point continues into wake reconnect and the full event path; the real physical sleep sample still needs `--require-sleep-wake`. `--require-outage` now requires fresh SSH probes to fail after down and recover after up; a `--outage-down true --outage-up true` negative sample fails as expected. Negative `--require-remote-mac` samples confirm Linux hosts and `127.0.0.1` Darwin loopback aliases are not counted as remote Mac candidates. Validation on a separate remote Mac, real sleep/wake long-runs, and real VPN/network disconnect long-runs are still in progress.

## Acknowledgments

Agent Notifier is forked from [wxtsky/CodeIsland](https://github.com/wxtsky/CodeIsland), with the remote SSH direction built for this fork. CodeIsland was inspired by [claude-island](https://github.com/farouqaldori/claude-island) by [@farouqaldori](https://github.com/farouqaldori).

## Star History

<a href="https://www.star-history.com/?repos=ripley-xl%2Fagent-notifier&type=date&legend=bottom-right">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=ripley-xl/agent-notifier&type=date&legend=top-left" />
 </picture>
</a>

## License

MIT License. See [LICENSE](LICENSE) for details.
