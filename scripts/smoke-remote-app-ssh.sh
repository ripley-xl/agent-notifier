#!/usr/bin/env bash
set -euo pipefail

ITERATIONS="${SMOKE_ITERATIONS:-1}"
FLAP_CYCLES="${SMOKE_FLAP_CYCLES:-1}"
SLEEP_WAKE_PAUSE_SECONDS="${AGENT_NOTIFIER_SMOKE_SLEEP_WAKE_PAUSE_SECONDS:-0}"
SNAPSHOT_DIR="${GUI_SNAPSHOT_DIR:-}"
SSH_OUTAGE_DOWN_COMMAND="${AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_DOWN_COMMAND:-}"
SSH_OUTAGE_UP_COMMAND="${AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_UP_COMMAND:-}"
SSH_OUTAGE_HOST_INDEX="${AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX:-0}"
MANAGER_SPOOL_ONLY="${AGENT_NOTIFIER_MANAGER_SPOOL_ONLY:-0}"
SSH_ARGS=()

usage() {
  echo "usage: $0 [--manager-spool-only] [--iterations N] [--flap-cycles N] [--sleep-wake-pause SECONDS] [--snapshot-dir DIR] [--ssh-arg ARG] <ssh-host-or-alias> [more-hosts...]" >&2
}

is_zero_duration() {
  [[ "$1" =~ ^0+([.][0]+)?$ ]]
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --iterations)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      ITERATIONS="$2"
      shift 2
      ;;
    --flap-cycles)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      FLAP_CYCLES="$2"
      shift 2
      ;;
    --sleep-wake-pause)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      SLEEP_WAKE_PAUSE_SECONDS="$2"
      shift 2
      ;;
    --snapshot-dir)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      SNAPSHOT_DIR="$2"
      shift 2
      ;;
    --ssh-arg)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      SSH_ARGS+=("$2")
      shift 2
      ;;
    --ssh-arg=*)
      SSH_ARGS+=("${1#--ssh-arg=}")
      shift
      ;;
    --manager-spool-only)
      MANAGER_SPOOL_ONLY=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage
      exit 64
      ;;
    *)
      break
      ;;
  esac
done

if [[ $# -lt 1 ]]; then
  usage
  exit 64
fi

if ! [[ "$ITERATIONS" =~ ^[0-9]+$ ]] || [[ "$ITERATIONS" -lt 1 ]]; then
  echo "--iterations must be a positive integer" >&2
  exit 64
fi

if ! [[ "$FLAP_CYCLES" =~ ^[0-9]+$ ]] || [[ "$FLAP_CYCLES" -lt 1 ]]; then
  echo "--flap-cycles must be a positive integer" >&2
  exit 64
fi

if ! [[ "$SLEEP_WAKE_PAUSE_SECONDS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  echo "--sleep-wake-pause must be a non-negative number" >&2
  exit 64
fi

if [[ "$MANAGER_SPOOL_ONLY" != "0" && "$MANAGER_SPOOL_ONLY" != "1" ]]; then
  echo "--manager-spool-only must be 0 or 1 when set through AGENT_NOTIFIER_MANAGER_SPOOL_ONLY" >&2
  exit 64
fi

if [[ -n "$SNAPSHOT_DIR" ]]; then
  mkdir -p "$SNAPSHOT_DIR"
  SNAPSHOT_DIR="$(cd "$SNAPSHOT_DIR" && pwd)"
fi

HOSTS=("$@")
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

APP_PATH="${APP_PATH:-$REPO_ROOT/.build/dmg-staging/Agent Notifier.app}"
APP_BIN="$APP_PATH/Contents/MacOS/agent-notifier"
HOOK_SOURCE="$REPO_ROOT/Sources/CodeIsland/Resources/codeisland-remote-hook.py"
KEYCHAIN_SERVICE="com.agentnotifier.remote-secret"
if ((${#SSH_ARGS[@]} > 0)); then
  SMOKE_SSH_ARGS_B64="$(python3 - "${SSH_ARGS[@]}" <<'PY'
import base64
import json
import sys

print(base64.b64encode(json.dumps(sys.argv[1:], separators=(",", ":")).encode("utf-8")).decode("ascii"))
PY
)"
else
  SMOKE_SSH_ARGS_B64="$(python3 - <<'PY'
import base64
import json

print(base64.b64encode(json.dumps([], separators=(",", ":")).encode("utf-8")).decode("ascii"))
PY
)"
fi

if [[ ! -x "$APP_BIN" ]]; then
  echo "missing app executable: $APP_BIN" >&2
  echo "build it first with: BUILD_ARCH=arm64 SKIP_SIGN=1 SKIP_NOTARIZE=1 ./scripts/build-dmg.sh 1.0.29" >&2
  exit 1
fi

if [[ ! -f "$HOOK_SOURCE" ]]; then
  echo "missing remote hook source: $HOOK_SOURCE" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-notifier-remote-app-smoke.XXXXXX")"
LOCAL_SOCKET="$WORK_DIR/events.sock"
CONTROL_SOCKET="$WORK_DIR/control.sock"
APP_LOG="$WORK_DIR/app.log"
APP_PID=""
MANAGER_REMOTE_TMP="/tmp/agent-notifier-manager-smoke-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
MANAGER_REMOTE_HOME="$MANAGER_REMOTE_TMP/home"

HOST_IDS=()
REMOTE_SECRETS=()
KEYCHAIN_ACCOUNTS=()
REMOTE_TMP_HOSTS=()
REMOTE_TMPS=()
REMOTE_HOMES=()
REMOTE_HOOKS=()
REMOTE_SOCKETS=()
REMOTE_SPOOLS=()
SSH_PIDS=()
SSH_LOGS=()
MANAGER_HOST_IDS=()

remote_ssh() {
  local host="$1"
  shift
  local ssh_cmd=(ssh)
  if ((${#SSH_ARGS[@]} > 0)); then
    ssh_cmd+=("${SSH_ARGS[@]}")
  fi
  ssh_cmd+=(-o ClearAllForwardings=yes)
  ssh_cmd+=("$host" "$@")
  "${ssh_cmd[@]}"
}

probe_ssh_access() {
  local host="$1"
  local log_path="$2"
  local ssh_cmd=(ssh)
  if ((${#SSH_ARGS[@]} > 0)); then
    ssh_cmd+=("${SSH_ARGS[@]}")
  fi
  ssh_cmd+=(
    -S none
    -o BatchMode=yes
    -o ControlMaster=no
    -o ControlPersist=no
    -o ConnectTimeout=8
    -o ConnectionAttempts=1
    -o ClearAllForwardings=yes
    "$host"
    'printf agent-notifier-ssh-probe-ok'
  )
  {
    echo "$ ${ssh_cmd[*]}"
    "${ssh_cmd[@]}"
    echo
  } >"$log_path" 2>&1
}

require_ssh_access_available() {
  local host="$1"
  local label="$2"
  local log_path="$WORK_DIR/ssh-probe-$(printf '%s' "$label" | tr -c 'A-Za-z0-9_.-' '-').log"
  if probe_ssh_access "$host" "$log_path"; then
    echo "ok remote app SSH smoke: SSH access available for $host ($label)" >&2
    return
  fi
  echo "expected SSH access to be available for $host ($label); log: $log_path" >&2
  tail -40 "$log_path" >&2 || true
  exit 1
}

require_ssh_access_unavailable() {
  local host="$1"
  local label="$2"
  local log_path="$WORK_DIR/ssh-probe-$(printf '%s' "$label" | tr -c 'A-Za-z0-9_.-' '-').log"
  if probe_ssh_access "$host" "$log_path"; then
    echo "expected SSH access to be unavailable for $host ($label), but probe succeeded; log: $log_path" >&2
    tail -40 "$log_path" >&2 || true
    exit 1
  fi
  echo "ok remote app SSH smoke: SSH access unavailable for $host ($label)" >&2
}

remote_upload() {
  local source="$1"
  local host="$2"
  local destination="$3"
  remote_ssh "$host" "cat > $(printf '%q' "$destination")" <"$source"
}

cleanup() {
  local status=$?
  local pid
  for pid in "${SSH_PIDS[@]:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  local account
  for account in "${KEYCHAIN_ACCOUNTS[@]:-}"; do
    security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$account" >/dev/null 2>&1 || true
  done
  local index
  for index in "${!REMOTE_TMPS[@]}"; do
    if [[ -n "${REMOTE_TMPS[$index]}" ]]; then
      remote_ssh "${REMOTE_TMP_HOSTS[$index]}" "rm -rf $(printf '%q' "${REMOTE_TMPS[$index]}")" >/dev/null 2>&1 || true
    fi
  done
  local cleanup_host
  for cleanup_host in "${HOSTS[@]:-}"; do
    remote_ssh "$cleanup_host" "rm -rf $(printf '%q' "$MANAGER_REMOTE_TMP")" >/dev/null 2>&1 || true
  done
  local manager_host_id
  for manager_host_id in "${MANAGER_HOST_IDS[@]:-}"; do
    while IFS= read -r manager_pid; do
      if [[ -n "$manager_pid" ]]; then
        kill "$manager_pid" 2>/dev/null || true
      fi
    done < <(ps -axo pid=,command= | awk -v id="$manager_host_id" '$0 ~ id && $0 ~ /ssh -N -T/ {print $1}')
    local host
    for host in "${HOSTS[@]:-}"; do
      remote_ssh "$host" "rm -rf /tmp/agent-notifier-*-${manager_host_id}" >/dev/null 2>&1 || true
    done
  done
  rm -f "$LOCAL_SOCKET"
  rm -f "$CONTROL_SOCKET"
  if [[ "$status" -eq 0 ]]; then
    rm -rf "$WORK_DIR"
  else
    echo "remote app smoke logs kept at: $WORK_DIR" >&2
    if [[ -s "$APP_LOG" ]]; then
      echo "--- app log tail ---" >&2
      tail -80 "$APP_LOG" >&2
    fi
    local log
  for log in "${SSH_LOGS[@]:-}"; do
      if [[ -s "$log" ]]; then
        echo "--- ssh forward log tail: $(basename "$log") ---" >&2
        tail -80 "$log" >&2
      fi
    done
  fi
  exit "$status"
}
trap cleanup EXIT

setup_remote_host() {
  local index="$1"
  local host="$2"
  local host_id="app-smoke-${index}-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
  local secret
  secret="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  local keychain_account="remote-host:$host_id"
  local remote_tmp
  remote_tmp="$(remote_ssh "$host" 'mktemp -d /tmp/agent-notifier-app-smoke.XXXXXX')"
  local remote_home="$remote_tmp/home"
  local remote_hook="$remote_tmp/agent-notifier-remote-hook.py"
  local remote_socket="$remote_tmp/events.sock"
  local remote_spool="$remote_tmp/spool"
  local ssh_log="$WORK_DIR/ssh-forward-$index.log"

  HOST_IDS[$index]="$host_id"
  KEYCHAIN_ACCOUNTS[$index]="$keychain_account"
  REMOTE_TMP_HOSTS[$index]="$host"
  REMOTE_TMPS[$index]="$remote_tmp"
  REMOTE_HOMES[$index]="$remote_home"
  REMOTE_HOOKS[$index]="$remote_hook"
  REMOTE_SOCKETS[$index]="$remote_socket"
  REMOTE_SPOOLS[$index]="$remote_spool"
  SSH_LOGS[$index]="$ssh_log"
  REMOTE_SECRETS[$index]="$secret"

  security delete-generic-password -s "$KEYCHAIN_SERVICE" -a "$keychain_account" >/dev/null 2>&1 || true
  security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$keychain_account" -w "$secret" >/dev/null

  remote_upload "$HOOK_SOURCE" "$host" "$remote_hook"

  remote_ssh "$host" "python3 - $(printf '%q' "$remote_home") $(printf '%q' "$remote_hook") $(printf '%q' "$host_id") $(printf '%q' "$secret")" <<'PY'
import json
import os
import pathlib
import stat
import sys

remote_home = pathlib.Path(sys.argv[1])
remote_hook = pathlib.Path(sys.argv[2])
host_id = sys.argv[3]
secret = sys.argv[4]
auth_dir = remote_home / ".agent-notifier" / "hosts" / host_id
auth_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
os.chmod(auth_dir, 0o700)
auth_path = auth_dir / "auth.json"
auth_path.write_text(json.dumps({"version": 1, "host_id": host_id, "secret": secret}, sort_keys=True) + "\n")
os.chmod(auth_path, 0o600)
os.chmod(remote_hook, 0o755)
if stat.S_IMODE(auth_path.stat().st_mode) & 0o077:
    raise SystemExit("remote auth.json permissions are too open")
PY
}

start_remote_forwarder() {
  local index="$1"
  local host="${HOSTS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local ssh_log="${SSH_LOGS[$index]}"

  remote_ssh "$host" "rm -f $(printf '%q' "$remote_socket")" >>"$ssh_log" 2>&1 || true

  local ssh_cmd=(
    ssh -N -T
    -o BatchMode=yes \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=2 \
    -o StreamLocalBindUnlink=yes \
    -o StreamLocalBindMask=0177 \
    -o ControlMaster=no \
    -o ControlPath=none
  )
  if ((${#SSH_ARGS[@]} > 0)); then
    ssh_cmd+=("${SSH_ARGS[@]}")
  fi
  ssh_cmd+=(-R "$remote_socket:$LOCAL_SOCKET" "$host")
  "${ssh_cmd[@]}" > /dev/null 2>"$ssh_log" &
  SSH_PIDS[$index]=$!
}

wait_for_forwarder() {
  local index="$1"
  local pid="${SSH_PIDS[$index]}"
  for _ in $(seq 1 30); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "ssh reverse socket forward failed for ${HOSTS[$index]}" >&2
      exit 1
    fi
    sleep 0.1
  done
}

validate_remote_host() {
  local index="$1"
  local iteration="${2:-1}"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local remote_spool="${REMOTE_SPOOLS[$index]}"
  local session_id="smoke-remote-app-ssh-$index-i$iteration"

  local health_out
  health_out="$(
    remote_ssh "$host" \
      "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=agent-notifier CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") python3 $(printf '%q' "$remote_hook") --health"
  )"

  python3 - "$host_id" "$health_out" <<'PY'
import json
import sys

host_id = sys.argv[1]
lines = [line for line in sys.argv[2].splitlines() if line.strip()]
if not lines:
    raise SystemExit("health probe returned no output")
data = json.loads(lines[-1])
if data.get("ok") is not True or data.get("host_id") != host_id:
    raise SystemExit(f"unexpected health response: {data!r}")
PY

  python3 - "$session_id" <<'PY' | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=agent-notifier CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") CODEISLAND_SPOOL_DIR=$(printf '%q' "$remote_spool") python3 $(printf '%q' "$remote_hook")"
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "SessionStart",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "transcript_path": f"/tmp/{session_id}.jsonl",
    "message": "remote app ssh smoke",
}, separators=(",", ":")))
PY

  remote_ssh "$host" "python3 - $(printf '%q' "$remote_spool")" <<'PY'
import pathlib
import sys

spool = pathlib.Path(sys.argv[1])
if spool.exists() and any(spool.glob("*.json")):
    raise SystemExit("remote event fell back to spool instead of live app socket")
PY

  echo "ok remote app SSH smoke: packaged app HookServer accepted signed health and live non-blocking event from $host"
}

send_remote_session_start() {
  local index="$1"
  local session_id="$2"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"

  python3 - "$session_id" <<'PY' | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") python3 $(printf '%q' "$remote_hook")"
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "SessionStart",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "transcript_path": f"/tmp/{session_id}.jsonl",
    "message": "remote app ssh blocking smoke",
}, separators=(",", ":")))
PY
}

send_control_command() {
  local command="$1"
  local answer="${2:-}"
  python3 - "$CONTROL_SOCKET" "$command" "$answer" <<'PY'
import json
import socket
import sys

path = sys.argv[1]
command = sys.argv[2]
answer = sys.argv[3]
payload = {"command": command, "wait": True, "timeout_ms": 15000}
if answer:
    payload["answer"] = answer
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
    sock.settimeout(20)
    sock.connect(path)
    sock.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sock.shutdown(socket.SHUT_WR)
    chunks = []
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        chunks.append(chunk)
raw = b"".join(chunks).decode("utf-8")
data = json.loads(raw)
if data.get("ok") is not True:
    raise SystemExit(f"smoke control command failed: {data!r}")
PY
}

send_control_payload() {
  local payload="$1"
  python3 - "$CONTROL_SOCKET" "$payload" <<'PY'
import json
import socket
import sys

path = sys.argv[1]
payload = json.loads(sys.argv[2])
timeout = max(20, min(int(payload.get("timeout_ms", 15000)) / 1000.0 + 30, 270))
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
    sock.settimeout(timeout)
    sock.connect(path)
    sock.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sock.shutdown(socket.SHUT_WR)
    chunks = []
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        chunks.append(chunk)
raw = b"".join(chunks).decode("utf-8")
data = json.loads(raw)
if data.get("ok") is not True:
    raise SystemExit(f"smoke control payload failed: {data!r}")
print(json.dumps(data, sort_keys=True, separators=(",", ":")))
PY
}

cache_remote_secrets_in_app() {
  local index
  for index in "${!HOST_IDS[@]}"; do
    local host_id="${HOST_IDS[$index]}"
    local secret="${REMOTE_SECRETS[$index]}"
    local payload
    payload=$(python3 - "$host_id" "$secret" <<'PY'
import json
import sys

print(json.dumps({
    "command": "cacheRemoteSecret",
    "host_id": sys.argv[1],
    "secret": sys.argv[2],
}, separators=(",", ":")))
PY
)
    send_control_payload "$payload" >/dev/null
  done
}

wait_for_remote_session() {
  local session_id="$1"
  local host_id="$2"

  python3 - "$CONTROL_SOCKET" "$session_id" "$host_id" <<'PY'
import json
import socket
import sys

path = sys.argv[1]
session_id = sys.argv[2]
host_id = sys.argv[3]
payload = {
    "command": "waitSession",
    "session_id": session_id,
    "remote_host_id": host_id,
    "wait": True,
    "timeout_ms": 15000,
}
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
    sock.settimeout(20)
    sock.connect(path)
    sock.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sock.shutdown(socket.SHUT_WR)
    chunks = []
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        chunks.append(chunk)
raw = b"".join(chunks).decode("utf-8")
data = json.loads(raw)
if data.get("ok") is not True:
    raise SystemExit(f"waitSession failed: {data!r}")
if data.get("remote_host_id") != host_id:
    raise SystemExit(f"waitSession remote host mismatch: {data!r}")
if data.get("session_is_remote") is not True:
    raise SystemExit(f"waitSession did not mark the session remote: {data!r}")
PY
}

capture_visual_snapshot() {
  if [[ -z "$SNAPSHOT_DIR" ]]; then
    return 0
  fi

  local index="$1"
  local iteration="$2"
  local kind="$3"
  local path="$SNAPSHOT_DIR/remote-${kind}-host${index}-i${iteration}.png"

  sleep 0.7

  python3 - "$CONTROL_SOCKET" "$path" "$kind" <<'PY'
import json
import pathlib
import socket
import sys
import time

control_socket = sys.argv[1]
snapshot_path = pathlib.Path(sys.argv[2])
kind = sys.argv[3]
expected_surface = {
    "permission": "approvalCard",
    "question": "questionCard",
}.get(kind)

def request_snapshot():
    payload = {
        "command": "snapshotWindow",
        "path": str(snapshot_path),
        "timeout_ms": 5000,
    }
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(10)
        sock.connect(control_socket)
        sock.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
        sock.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
    return json.loads(b"".join(chunks).decode("utf-8"))

last = None
last_reason = None
for _ in range(50):
    data = request_snapshot()
    last = data
    if data.get("ok") is True:
        width = int(data.get("width", 0))
        height = int(data.get("height", 0))
        png_bytes = int(data.get("png_bytes", 0))
        sample_count = int(data.get("sample_count", 0))
        visible_samples = int(data.get("visible_samples", 0))
        luminance_spread = float(data.get("luminance_spread", 0))
        if expected_surface and data.get("surface") != expected_surface:
            last_reason = f"surface {data.get('surface')!r} != {expected_surface!r}"
        elif width < 80 or height < 30:
            last_reason = f"snapshot window is too small: {data!r}"
        elif png_bytes < 512 or not snapshot_path.exists() or snapshot_path.stat().st_size < 512:
            last_reason = f"snapshot png is too small: {data!r}"
        elif sample_count <= 0 or visible_samples < 250:
            last_reason = f"snapshot has too little visible content: {data!r}"
        elif luminance_spread < 0.003:
            last_reason = f"snapshot appears blank: {data!r}"
        else:
            print(json.dumps(data, sort_keys=True, separators=(",", ":")))
            raise SystemExit(0)
    else:
        last_reason = data.get("error") or repr(data)
    time.sleep(0.1)

raise SystemExit(f"snapshot command did not produce a valid {kind} window: {last_reason}; last={last!r}")
PY

  echo "ok remote app SSH smoke: captured GUI snapshot $path"
}

wait_for_process_exit() {
  local pid="$1"
  local label="$2"
  local timeout_seconds="$3"
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [[ "$waited" -ge "$timeout_seconds" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      echo "$label did not exit within ${timeout_seconds}s" >&2
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null || return $?
}

assert_no_unexpected_hook_stderr() {
  local path="$1"
  local label="$2"
  python3 - "$path" "$label" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
label = sys.argv[2]
if not path.exists():
    raise SystemExit(0)

allowed = [
    re.compile(r"^authz success$"),
    re.compile(r"^Warning: remote port forwarding failed for listen port \d+$"),
]
unexpected = []
for line in path.read_text(errors="replace").splitlines():
    stripped = line.strip()
    if not stripped:
        continue
    if any(pattern.match(stripped) for pattern in allowed):
        continue
    unexpected.append(line)

if unexpected:
    raise SystemExit(f"{label} wrote unexpected stderr:\n" + "\n".join(unexpected))
PY
}

validate_blocking_permission() {
  local index="$1"
  local iteration="${2:-1}"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local session_id="smoke-remote-app-ssh-permission-$index-i$iteration"
  local stdout_path="$WORK_DIR/blocking-permission-$index-i$iteration.out"
  local stderr_path="$WORK_DIR/blocking-permission-$index-i$iteration.err"
  local event
  event="$(python3 - "$session_id" <<'PY'
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "PermissionRequest",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "tool_name": "Bash",
    "tool_input": {
        "command": "echo agent-notifier-blocking-smoke",
        "description": "Run blocking smoke command",
    },
}, separators=(",", ":")))
PY
)"

  send_remote_session_start "$index" "$session_id"

  printf '%s' "$event" | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") python3 $(printf '%q' "$remote_hook")" \
    >"$stdout_path" 2>"$stderr_path" &
  local hook_pid=$!

  send_control_command waitPermission
  capture_visual_snapshot "$index" "$iteration" "permission"
  send_control_command approvePermission

  if ! wait "$hook_pid"; then
    echo "remote blocking permission hook failed for $host" >&2
    assert_no_unexpected_hook_stderr "$stderr_path" "remote blocking permission hook for $host" >&2 || true
    exit 1
  fi

  python3 - "$stdout_path" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
lines = [line for line in path.read_text().splitlines() if line.strip()]
if not lines:
    raise SystemExit("blocking permission returned no response")
data = json.loads(lines[-1])
behavior = data.get("hookSpecificOutput", {}).get("decision", {}).get("behavior")
if behavior != "allow":
    raise SystemExit(f"unexpected blocking permission response: {data!r}")
PY

  echo "ok remote app SSH smoke: blocking permission approved through real app HookServer from $host"
}

validate_blocking_question() {
  local index="$1"
  local iteration="${2:-1}"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local session_id="smoke-remote-app-ssh-question-$index-i$iteration"
  local answer="smoke-answer-$index-i$iteration"
  local stdout_path="$WORK_DIR/blocking-question-$index-i$iteration.out"
  local stderr_path="$WORK_DIR/blocking-question-$index-i$iteration.err"
  local event
  event="$(python3 - "$session_id" "$answer" <<'PY'
import json
import sys

session_id = sys.argv[1]
answer = sys.argv[2]
question_text = "Which smoke answer should Agent Notifier return?"
print(json.dumps({
    "hook_event_name": "PermissionRequest",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "tool_name": "AskUserQuestion",
    "tool_input": {
        "questions": [{
            "header": "Smoke",
            "question": question_text,
            "options": [
                {"label": answer, "description": "Expected smoke answer"},
                {"label": "wrong-answer", "description": "Unexpected answer"},
            ],
        }]
    },
}, separators=(",", ":")))
PY
)"

  send_remote_session_start "$index" "$session_id"

  printf '%s' "$event" | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") python3 $(printf '%q' "$remote_hook")" \
    >"$stdout_path" 2>"$stderr_path" &
  local hook_pid=$!

  send_control_command waitQuestion
  capture_visual_snapshot "$index" "$iteration" "question"
  send_control_command answerQuestion "$answer"

  if ! wait "$hook_pid"; then
    echo "remote blocking question hook failed for $host" >&2
    assert_no_unexpected_hook_stderr "$stderr_path" "remote blocking question hook for $host" >&2 || true
    exit 1
  fi

  python3 - "$stdout_path" "$answer" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
expected_answer = sys.argv[2]
question_text = "Which smoke answer should Agent Notifier return?"
lines = [line for line in path.read_text().splitlines() if line.strip()]
if not lines:
    raise SystemExit("blocking question returned no response")
data = json.loads(lines[-1])
decision = data.get("hookSpecificOutput", {}).get("decision", {})
if decision.get("behavior") != "allow":
    raise SystemExit(f"unexpected blocking question decision: {data!r}")
updated_input = decision.get("updatedInput", {})
answers = updated_input.get("answers", {})
if answers.get(question_text) != expected_answer:
    raise SystemExit(f"blocking question answer mismatch: {data!r}")
PY

  echo "ok remote app SSH smoke: blocking question answered through real app HookServer from $host"
}

validate_pending_disconnect() {
  local index="$1"
  local flap_cycle="${2:-1}"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local session_id="smoke-remote-app-ssh-disconnect-$index-flap-$flap_cycle"
  local stdout_path="$WORK_DIR/pending-disconnect-$index-flap-$flap_cycle.out"
  local stderr_path="$WORK_DIR/pending-disconnect-$index-flap-$flap_cycle.err"
  local event
  event="$(python3 - "$session_id" <<'PY'
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "PermissionRequest",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "tool_name": "Bash",
    "tool_input": {
        "command": "echo agent-notifier-disconnect-smoke",
        "description": "Validate pending approval disconnect cleanup",
    },
}, separators=(",", ":")))
PY
)"

  printf '%s' "$event" | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") python3 $(printf '%q' "$remote_hook")" \
    >"$stdout_path" 2>"$stderr_path" &
  local hook_pid=$!

  send_control_command waitPermission

  local ssh_pid="${SSH_PIDS[$index]}"
  if [[ -n "$ssh_pid" ]] && kill -0 "$ssh_pid" 2>/dev/null; then
    kill "$ssh_pid" 2>/dev/null || true
    wait "$ssh_pid" 2>/dev/null || true
    SSH_PIDS[$index]=""
  fi

  if ! wait_for_process_exit "$hook_pid" "remote pending-disconnect hook for $host" 20; then
    assert_no_unexpected_hook_stderr "$stderr_path" "remote pending-disconnect hook for $host" >&2 || true
    exit 1
  fi

  send_control_command waitNoPending

  python3 - "$stdout_path" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
if path.exists() and path.read_text().strip():
    raise SystemExit(f"pending disconnect unexpectedly returned a response: {path.read_text()!r}")
PY

  echo "ok remote app SSH smoke: pending permission drained after SSH tunnel disconnect from $host (flap $flap_cycle/$FLAP_CYCLES)"
}

remote_manager_payload() {
  local command="$1"
  local host_id="${2:-}"
  local host="${3:-}"
  python3 - "$command" "$host_id" "$host" "$SMOKE_SSH_ARGS_B64" "$MANAGER_SPOOL_ONLY" <<'PY'
import base64
import json
import sys

command = sys.argv[1]
host_id = sys.argv[2]
ssh_host = sys.argv[3]
ssh_args_b64 = sys.argv[4] if len(sys.argv) > 4 else ""
manager_spool_only = (sys.argv[5] if len(sys.argv) > 5 else "0") == "1"
payload = {"command": command}
if host_id:
    payload["host_id"] = host_id
if command == "addRemoteHost":
    extra_ssh_args = []
    if ssh_args_b64:
        extra_ssh_args = json.loads(base64.b64decode(ssh_args_b64).decode("utf-8"))
    payload.update({
        "name": "manager-smoke",
        "ssh_host": ssh_host,
        "extra_ssh_args": extra_ssh_args,
        "auto_connect": not manager_spool_only,
    })
elif command == "waitRemoteHealthy":
    payload.update({
        "wait": True,
        "timeout_ms": 180000,
    })
elif command == "waitRemoteUnhealthy":
    payload.update({
        "wait": True,
        "timeout_ms": 60000,
    })
print(json.dumps(payload, separators=(",", ":")))
PY
}

assert_manager_smoke_host_count() {
  local response="$1"
  local expected="$2"
  python3 - "$response" "$expected" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
expected = int(sys.argv[2])
actual = data.get("manager_smoke_host_count")
if actual != expected:
    raise SystemExit(f"manager_smoke_host_count={actual!r}, expected {expected}")
PY
}

wait_remote_spool_status() {
  local host_id="$1"
  python3 - "$CONTROL_SOCKET" "$host_id" <<'PY'
import json
import socket
import sys
import time

control_socket = sys.argv[1]
host_id = sys.argv[2]
last = None

def request_status():
    payload = {
        "command": "remoteHostStatus",
        "host_id": host_id,
        "timeout_ms": 5000,
    }
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(10)
        sock.connect(control_socket)
        sock.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
        sock.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
    return json.loads(b"".join(chunks).decode("utf-8"))

deadline = time.time() + 180
while time.time() < deadline:
    last = request_status()
    if (
        last.get("ok") is True
        and last.get("transport_mode") == "spool"
        and last.get("spool_drain_active") is True
    ):
        endpoint = str(last.get("endpoint") or "")
        if not endpoint:
            raise SystemExit(f"spool mode did not report an endpoint: {last!r}")
        print(json.dumps(last, sort_keys=True, separators=(",", ":")))
        raise SystemExit(0)
    time.sleep(0.25)

raise SystemExit(f"remote host did not enter spool mode: {last!r}")
PY
}

assert_spool_drain_result() {
  local response="$1"
  python3 - "$response" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
if data.get("spool_fetched", 0) < 1:
    raise SystemExit(f"spool drain fetched no records: {data!r}")
if data.get("spool_delivered", 0) < 1:
    raise SystemExit(f"spool drain delivered no records: {data!r}")
if data.get("spool_acknowledged", 0) < 1:
    raise SystemExit(f"spool drain acknowledged no records: {data!r}")
if data.get("spool_failed", 0) != 0:
    raise SystemExit(f"spool drain reported failures: {data!r}")
PY
}

json_field() {
  local response="$1"
  local field="$2"
  python3 - "$response" "$field" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
value = data.get(sys.argv[2], "")
if value is None:
    value = ""
print(value)
PY
}

runtime_id_for_host_id() {
  local host_id="$1"
  python3 - "$host_id" <<'PY'
import re
import sys

value = sys.argv[1]
replaced = re.sub(r"[^A-Za-z0-9_.-]", "-", value)
collapsed = re.sub(r"-+", "-", replaced).strip("-_.")
limited = collapsed[:48].strip("-_.")
print(limited or "host")
PY
}

run_ssh_outage_command() {
  local command="$1"
  if [[ -z "$command" ]]; then
    return
  fi
  /bin/bash -lc "$command"
}

validate_remote_manager_coordinators() {
  local expected_count="${#HOSTS[@]}"
  local response
  response="$(send_control_payload '{"command":"clearSmokeRemoteHosts"}')"
  assert_manager_smoke_host_count "$response" 0
  echo "remote manager smoke: clearSmokeRemoteHosts" >&2

  local manager_ids=()
  local index
  for index in "${!HOSTS[@]}"; do
    local host="${HOSTS[$index]}"
    local host_id="manager-smoke-${index}-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
    manager_ids[$index]="$host_id"
    MANAGER_HOST_IDS+=("$host_id")
    KEYCHAIN_ACCOUNTS+=("remote-host:$host_id")

    echo "remote manager smoke: addRemoteHost[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload addRemoteHost "$host_id" "$host")")"
    assert_manager_smoke_host_count "$response" "$((index + 1))"
  done

  for index in "${!manager_ids[@]}"; do
    echo "remote manager smoke: connectRemoteHost[$index]" >&2
    send_control_payload "$(remote_manager_payload connectRemoteHost "${manager_ids[$index]}")" >/dev/null
  done

  for index in "${!manager_ids[@]}"; do
    echo "remote manager smoke: waitRemoteHealthy[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload waitRemoteHealthy "${manager_ids[$index]}")")"
    assert_manager_smoke_host_count "$response" "$expected_count"
  done

  if [[ -n "$SSH_OUTAGE_DOWN_COMMAND" || -n "$SSH_OUTAGE_UP_COMMAND" ]]; then
    if [[ -z "$SSH_OUTAGE_DOWN_COMMAND" || -z "$SSH_OUTAGE_UP_COMMAND" ]]; then
      echo "both AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_DOWN_COMMAND and AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_UP_COMMAND are required" >&2
      exit 64
    fi
    if ! [[ "$SSH_OUTAGE_HOST_INDEX" =~ ^[0-9]+$ ]] || [[ "$SSH_OUTAGE_HOST_INDEX" -ge "${#manager_ids[@]}" ]]; then
      echo "AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX must select an existing host index" >&2
      exit 64
    fi

    local outage_index="$SSH_OUTAGE_HOST_INDEX"
    local outage_host="${HOSTS[$outage_index]}"
    local outage_host_id="${manager_ids[$outage_index]}"

    echo "remote manager smoke: verifySSHAccessBeforeOutage[$outage_index]" >&2
    require_ssh_access_available "$outage_host" "outage-$outage_index-before"

    echo "remote manager smoke: breakSSHAccess[$outage_index]" >&2
    run_ssh_outage_command "$SSH_OUTAGE_DOWN_COMMAND"

    echo "remote manager smoke: verifySSHAccessDown[$outage_index]" >&2
    require_ssh_access_unavailable "$outage_host" "outage-$outage_index-down"

    echo "remote manager smoke: dropRemoteTunnel[$outage_index]" >&2
    send_control_payload "$(remote_manager_payload dropRemoteTunnel "$outage_host_id")" >/dev/null

    echo "remote manager smoke: waitRemoteUnhealthy[$outage_index]" >&2
    response="$(send_control_payload "$(remote_manager_payload waitRemoteUnhealthy "$outage_host_id")")"
    assert_manager_smoke_host_count "$response" "$expected_count"

    echo "remote manager smoke: restoreSSHAccess[$outage_index]" >&2
    run_ssh_outage_command "$SSH_OUTAGE_UP_COMMAND"

    echo "remote manager smoke: verifySSHAccessRestored[$outage_index]" >&2
    require_ssh_access_available "$outage_host" "outage-$outage_index-restored"

    echo "remote manager smoke: triggerRemoteWakeAfterSSHOutage[$outage_index]" >&2
    send_control_payload '{"command":"triggerRemoteWake"}' >/dev/null

    echo "remote manager smoke: waitRemoteHealthyAfterSSHOutage[$outage_index]" >&2
    response="$(send_control_payload "$(python3 - "$outage_host_id" <<'PY'
import json
import sys

print(json.dumps({
    "command": "waitRemoteHealthy",
    "host_id": sys.argv[1],
    "wait": True,
    "timeout_ms": 180000,
    "allow_failed": True,
}, separators=(",", ":")))
PY
)")"
    assert_manager_smoke_host_count "$response" "$expected_count"
    echo "ok remote app SSH smoke: RemoteManager recovered $outage_host after SSH access outage"
  fi

  if ! is_zero_duration "$SLEEP_WAKE_PAUSE_SECONDS"; then
    echo "remote manager smoke: sleepWakePause ${SLEEP_WAKE_PAUSE_SECONDS}s" >&2
    echo "ok remote app SSH smoke: live remote hosts are healthy; sleep/wake this Mac during the pause to collect a real sample" >&2
    sleep "$SLEEP_WAKE_PAUSE_SECONDS"
  fi

  echo "remote manager smoke: triggerRemoteWake" >&2
  send_control_payload '{"command":"triggerRemoteWake"}' >/dev/null

  for index in "${!manager_ids[@]}"; do
    echo "remote manager smoke: waitRemoteHealthyAfterWake[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload waitRemoteHealthy "${manager_ids[$index]}")")"
    assert_manager_smoke_host_count "$response" "$expected_count"
  done

  for index in "${!manager_ids[@]}"; do
    echo "remote manager smoke: disconnectRemoteHost[$index]" >&2
    send_control_payload "$(remote_manager_payload disconnectRemoteHost "${manager_ids[$index]}")" >/dev/null
  done

  for index in "${!manager_ids[@]}"; do
    echo "remote manager smoke: removeRemoteHost[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload removeRemoteHost "${manager_ids[$index]}")")"
    assert_manager_smoke_host_count "$response" "$((expected_count - index - 1))"
    remote_ssh "${HOSTS[$index]}" "rm -rf /tmp/agent-notifier-*-${manager_ids[$index]}" >/dev/null 2>&1 || true
  done

  echo "ok remote app SSH smoke: RemoteManager connected and wake-reconnected ${#HOSTS[@]} host(s) through the real SSH coordinator"
}

validate_remote_manager_spool_only() {
  local response
  response="$(send_control_payload '{"command":"clearSmokeRemoteHosts"}')"
  assert_manager_smoke_host_count "$response" 0
  echo "remote manager spool smoke: clearSmokeRemoteHosts" >&2

  local manager_ids=()
  local index
  for index in "${!HOSTS[@]}"; do
    local host="${HOSTS[$index]}"
    local host_id="manager-smoke-${index}-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
    manager_ids[$index]="$host_id"
    MANAGER_HOST_IDS+=("$host_id")
    KEYCHAIN_ACCOUNTS+=("remote-host:$host_id")

    echo "remote manager spool smoke: addRemoteHost[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload addRemoteHost "$host_id" "$host")")"
    assert_manager_smoke_host_count "$response" 1

    echo "remote manager spool smoke: connectRemoteHost[$index]" >&2
    send_control_payload "$(remote_manager_payload connectRemoteHost "$host_id")" >/dev/null

    echo "remote manager spool smoke: waitSpoolMode[$index]" >&2
    local status
    status="$(wait_remote_spool_status "$host_id")"
    assert_manager_smoke_host_count "$status" 1

    local endpoint
    endpoint="$(json_field "$status" endpoint)"
    if [[ "$endpoint" != /* ]]; then
      echo "manager spool smoke expected a Unix socket endpoint, got: $endpoint" >&2
      exit 1
    fi

    local runtime_id
    runtime_id="$(runtime_id_for_host_id "$host_id")"
    local session_id="smoke-remote-manager-spool-$index"
    local stdout_path="$WORK_DIR/manager-spool-$index.out"
    local stderr_path="$WORK_DIR/manager-spool-$index.err"
    local manager_hook="$MANAGER_REMOTE_HOME/.agent-notifier/agent-notifier-remote-hook.py"

    remote_ssh "$host" "HOME=$(printf '%q' "$MANAGER_REMOTE_HOME") python3 - $(printf '%q' "$runtime_id") $(printf '%q' "$endpoint")" <<'PY'
import os
import pathlib
import shutil
import sys

runtime_id = sys.argv[1]
endpoint = sys.argv[2]
spool = pathlib.Path.home() / ".agent-notifier" / "spool" / runtime_id
shutil.rmtree(spool, ignore_errors=True)
if endpoint.startswith("/"):
    try:
        os.unlink(endpoint)
    except FileNotFoundError:
        pass
PY

    python3 - "$session_id" <<'PY' | remote_ssh "$host" \
      "HOME=$(printf '%q' "$MANAGER_REMOTE_HOME") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=manager-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$endpoint") python3 $(printf '%q' "$manager_hook")" \
      >"$stdout_path" 2>"$stderr_path"
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "SessionStart",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-manager-spool-smoke",
    "transcript_path": f"/tmp/{session_id}.jsonl",
    "message": "remote manager spool-only smoke",
}, separators=(",", ":")))
PY

    assert_no_unexpected_hook_stderr "$stderr_path" "manager spool event for $host"
    if [[ -s "$stdout_path" ]]; then
      echo "manager spool event unexpectedly returned output:" >&2
      cat "$stdout_path" >&2
      exit 1
    fi

    echo "remote manager spool smoke: drainRemoteSpool[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload drainRemoteSpool "$host_id")")"
    assert_spool_drain_result "$response"
    wait_for_remote_session "$session_id" "$host_id"

    echo "remote manager spool smoke: removeRemoteHost[$index]" >&2
    response="$(send_control_payload "$(remote_manager_payload removeRemoteHost "$host_id")")"
    assert_manager_smoke_host_count "$response" 0
    remote_ssh "$host" "rm -rf $(printf '%q' "$MANAGER_REMOTE_TMP") /tmp/agent-notifier-*-${host_id}" >/dev/null 2>&1 || true
  done

  echo "ok remote app SSH smoke: RemoteManager delivered spooled events for ${#HOSTS[@]} forwarding-disabled host(s)"
}

validate_spool_backlog_after_disconnect() {
  local index="$1"
  local flap_cycle="${2:-1}"
  local host="${HOSTS[$index]}"
  local host_id="${HOST_IDS[$index]}"
  local remote_home="${REMOTE_HOMES[$index]}"
  local remote_hook="${REMOTE_HOOKS[$index]}"
  local remote_socket="${REMOTE_SOCKETS[$index]}"
  local remote_spool="${REMOTE_SPOOLS[$index]}"
  local session_id="smoke-remote-app-ssh-spool-$index-flap-$flap_cycle"
  local stdout_path="$WORK_DIR/spool-backlog-$index-flap-$flap_cycle.out"
  local stderr_path="$WORK_DIR/spool-backlog-$index-flap-$flap_cycle.err"

  remote_ssh "$host" "rm -f $(printf '%q' "$remote_socket"); rm -rf $(printf '%q' "$remote_spool"); mkdir -p $(printf '%q' "$remote_spool"); chmod 700 $(printf '%q' "$remote_spool")"

  python3 - "$session_id" <<'PY' | remote_ssh "$host" \
    "HOME=$(printf '%q' "$remote_home") CODEISLAND_REMOTE_HOST_ID=$(printf '%q' "$host_id") CODEISLAND_REMOTE_HOST_NAME=app-smoke CODEISLAND_SOURCE=claude CODEISLAND_SOCKET_PATH=$(printf '%q' "$remote_socket") CODEISLAND_SPOOL_DIR=$(printf '%q' "$remote_spool") python3 $(printf '%q' "$remote_hook")" \
    >"$stdout_path" 2>"$stderr_path"
import json
import sys

session_id = sys.argv[1]
print(json.dumps({
    "hook_event_name": "SessionStart",
    "session_id": session_id,
    "cwd": "/tmp/agent-notifier-remote-app-smoke",
    "transcript_path": f"/tmp/{session_id}.jsonl",
    "message": "remote app ssh spool backlog smoke",
}, separators=(",", ":")))
PY

  assert_no_unexpected_hook_stderr "$stderr_path" "spool backlog event for $host"
  if [[ -s "$stdout_path" ]]; then
    echo "spool backlog event unexpectedly returned output:" >&2
    cat "$stdout_path" >&2
    exit 1
  fi

  local records
  records="$(
    remote_ssh "$host" "python3 - $(printf '%q' "$remote_spool")" <<'PY'
import base64
import json
import os
import pathlib
import stat
import sys

spool_dir = pathlib.Path(sys.argv[1])
if not spool_dir.exists():
    raise SystemExit("spool directory was not created")
st = spool_dir.stat()
if st.st_uid != os.getuid() or (stat.S_IMODE(st.st_mode) & 0o077):
    raise SystemExit("spool directory permissions are not private")
count = 0
for path in sorted(spool_dir.glob("*.json")):
    st = path.stat()
    if st.st_uid != os.getuid() or (stat.S_IMODE(st.st_mode) & 0o077):
        raise SystemExit(f"spool record permissions are not private: {path}")
    record = json.loads(path.read_text(encoding="utf-8"))
    record_id = record.get("id")
    wire = record.get("wire")
    if record_id != path.stem or not isinstance(wire, dict):
        raise SystemExit(f"invalid spool record: {path}")
    wire_bytes = json.dumps(wire, sort_keys=True, separators=(",", ":")).encode("utf-8")
    print(json.dumps({
        "id": record_id,
        "wire_b64": base64.b64encode(wire_bytes).decode("ascii"),
    }, sort_keys=True, separators=(",", ":")))
    count += 1
if count == 0:
    raise SystemExit("no spool records found")
PY
  )"

  local ack_ids_b64
  ack_ids_b64="$(python3 - "$LOCAL_SOCKET" "$session_id" "$host_id" "$records" <<'PY'
import base64
import json
import socket
import sys

socket_path = sys.argv[1]
expected_session_id = sys.argv[2]
expected_host_id = sys.argv[3]
record_text = sys.argv[4]

delivered = []
matched_expected_session = False
for line in [line for line in record_text.splitlines() if line.strip()]:
    record = json.loads(line)
    record_id = record["id"]
    wire_bytes = base64.b64decode(record["wire_b64"])
    wire = json.loads(wire_bytes)
    payload = json.loads(base64.b64decode(wire["payload_b64"]).decode("utf-8"))
    if payload.get("session_id") == expected_session_id:
        matched_expected_session = True
    if payload.get("_remote_host_id") != expected_host_id:
        raise SystemExit(f"spool payload remote host mismatch: {payload!r}")

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(20)
        sock.connect(socket_path)
        sock.sendall(wire_bytes)
        sock.shutdown(socket.SHUT_WR)
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
    response = b"".join(chunks)
    if not response:
        raise SystemExit(f"local HookServer returned no response for {record_id}")
    try:
        response_raw = json.loads(response.decode("utf-8"))
    except Exception:
        response_raw = None
    if isinstance(response_raw, dict) and response_raw.get("error"):
        raise SystemExit(f"local HookServer rejected spool record {record_id}: {response_raw!r}")
    if isinstance(response_raw, dict) and response_raw.get("protocol") == "agent-notifier.remote.v2":
        inner = json.loads(base64.b64decode(response_raw["payload_b64"]).decode("utf-8"))
        if isinstance(inner, dict) and inner.get("error"):
            raise SystemExit(f"local HookServer rejected spool record {record_id}: {inner!r}")
    delivered.append(record_id)

if not delivered:
    raise SystemExit("no spool records delivered")
if not matched_expected_session:
    raise SystemExit(f"expected session {expected_session_id!r} was not in delivered spool records")
print(base64.b64encode(json.dumps(delivered, separators=(",", ":")).encode("utf-8")).decode("ascii"))
PY
)"

  local acked
  acked="$(
    remote_ssh "$host" "python3 - $(printf '%q' "$remote_spool") $(printf '%q' "$ack_ids_b64")" <<'PY'
import base64
import json
import pathlib
import re
import sys

spool_dir = pathlib.Path(sys.argv[1])
ids = json.loads(base64.b64decode(sys.argv[2]).decode("utf-8"))
pattern = re.compile(r"^[0-9]+-[0-9a-f]{32}$")
acked = 0
for record_id in ids:
    if not isinstance(record_id, str) or not pattern.match(record_id):
        continue
    try:
        (spool_dir / f"{record_id}.json").unlink()
        acked += 1
    except FileNotFoundError:
        acked += 1
print(acked)
PY
  )"
  local expected_acks
  expected_acks="$(python3 - "$ack_ids_b64" <<'PY'
import base64
import json
import sys

print(len(json.loads(base64.b64decode(sys.argv[1]).decode("utf-8"))))
PY
)"
  if [[ "$acked" != "$expected_acks" ]]; then
    echo "spool ack mismatch for $host: acked=$acked expected=$expected_acks" >&2
    exit 1
  fi

  remote_ssh "$host" "python3 - $(printf '%q' "$remote_spool")" <<'PY'
import pathlib
import sys

spool = pathlib.Path(sys.argv[1])
remaining = sorted(path.name for path in spool.glob("*.json")) if spool.exists() else []
if remaining:
    raise SystemExit(f"spool records were not acknowledged: {remaining!r}")
PY

  wait_for_remote_session "$session_id" "$host_id"
  echo "ok remote app SSH smoke: replayed spooled non-blocking event after tunnel disconnect from $host (flap $flap_cycle/$FLAP_CYCLES)"
}

validate_reconnect_recovery() {
  local index="$1"
  local flap_cycle="${2:-1}"
  local host="${HOSTS[$index]}"
  local label="flap-$flap_cycle-reconnect"

  start_remote_forwarder "$index"
  wait_for_forwarder "$index"

  validate_remote_host "$index" "$label"
  validate_blocking_permission "$index" "$label"
  validate_blocking_question "$index" "$label"

  echo "ok remote app SSH smoke: recovered live path after SSH tunnel reconnect for $host (flap $flap_cycle/$FLAP_CYCLES)"
}

if [[ "$MANAGER_SPOOL_ONLY" != "1" ]]; then
  for index in "${!HOSTS[@]}"; do
    setup_remote_host "$index" "${HOSTS[$index]}"
  done
fi

CODEISLAND_SOCKET_PATH="$LOCAL_SOCKET" \
AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET="$CONTROL_SOCKET" \
AGENT_NOTIFIER_REMOTE_HOME_OVERRIDE="$MANAGER_REMOTE_HOME" \
AGENT_NOTIFIER_SKIP_STARTUP_SIDE_EFFECTS=1 \
"$APP_BIN" >"$APP_LOG" 2>&1 &
APP_PID=$!

for _ in $(seq 1 100); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    echo "app exited before HookServer became ready" >&2
    exit 1
  fi
  if [[ -S "$LOCAL_SOCKET" ]]; then
    break
  fi
  sleep 0.1
done

if [[ ! -S "$LOCAL_SOCKET" ]]; then
  echo "HookServer socket was not created: $LOCAL_SOCKET" >&2
  exit 1
fi

for _ in $(seq 1 100); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    echo "app exited before smoke control became ready" >&2
    exit 1
  fi
  if [[ -S "$CONTROL_SOCKET" ]]; then
    break
  fi
  sleep 0.1
done

if [[ ! -S "$CONTROL_SOCKET" ]]; then
  echo "Smoke control socket was not created: $CONTROL_SOCKET" >&2
  exit 1
fi

if [[ "$MANAGER_SPOOL_ONLY" == "1" ]]; then
  validate_remote_manager_spool_only
  exit 0
fi

cache_remote_secrets_in_app

validate_remote_manager_coordinators

for index in "${!HOSTS[@]}"; do
  start_remote_forwarder "$index"
done

for index in "${!HOSTS[@]}"; do
  wait_for_forwarder "$index"
done

for iteration in $(seq 1 "$ITERATIONS"); do
  for index in "${!HOSTS[@]}"; do
    validate_remote_host "$index" "$iteration"
    validate_blocking_permission "$index" "$iteration"
    validate_blocking_question "$index" "$iteration"
  done
  send_control_command status
  if [[ "$ITERATIONS" -gt 1 ]]; then
    echo "ok remote app SSH smoke: completed iteration $iteration/$ITERATIONS across ${#HOSTS[@]} remote host tunnel(s)"
  fi
done

for flap_cycle in $(seq 1 "$FLAP_CYCLES"); do
  for index in "${!HOSTS[@]}"; do
    validate_pending_disconnect "$index" "$flap_cycle"
    validate_spool_backlog_after_disconnect "$index" "$flap_cycle"
  done

  for index in "${!HOSTS[@]}"; do
    validate_reconnect_recovery "$index" "$flap_cycle"
  done

  if [[ "$FLAP_CYCLES" -gt 1 ]]; then
    echo "ok remote app SSH smoke: completed SSH tunnel flap cycle $flap_cycle/$FLAP_CYCLES across ${#HOSTS[@]} remote host tunnel(s)"
  fi
done

if [[ "${#HOSTS[@]}" -gt 1 ]]; then
  echo "ok remote app SSH smoke: validated ${#HOSTS[@]} concurrent remote host tunnels"
fi
