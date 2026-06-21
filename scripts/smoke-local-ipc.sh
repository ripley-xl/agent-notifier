#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

APP_PATH="${APP_PATH:-$REPO_ROOT/.build/dmg-staging/Agent Notifier.app}"
APP_BIN="$APP_PATH/Contents/MacOS/agent-notifier"
BRIDGE_BIN="$APP_PATH/Contents/Helpers/agent-notifier-bridge"

if [[ ! -x "$APP_BIN" ]]; then
  echo "missing app executable: $APP_BIN" >&2
  echo "build it first with: BUILD_ARCH=arm64 SKIP_SIGN=1 SKIP_NOTARIZE=1 ./scripts/build-dmg.sh 1.0.29" >&2
  exit 1
fi

if [[ ! -x "$BRIDGE_BIN" ]]; then
  echo "missing bridge executable: $BRIDGE_BIN" >&2
  echo "build it first with: BUILD_ARCH=arm64 SKIP_SIGN=1 SKIP_NOTARIZE=1 ./scripts/build-dmg.sh 1.0.29" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-notifier-smoke.XXXXXX")"
SOCKET="$WORK_DIR/events.sock"
APP_LOG="$WORK_DIR/app.log"
BRIDGE_LOG="$WORK_DIR/bridge.log"
APP_PID=""

cleanup() {
  local status=$?
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  rm -f "$SOCKET"
  if [[ "$status" -eq 0 ]]; then
    rm -rf "$WORK_DIR"
  else
    echo "smoke logs kept at: $WORK_DIR" >&2
    if [[ -s "$APP_LOG" ]]; then
      echo "--- app log tail ---" >&2
      tail -40 "$APP_LOG" >&2
    fi
    if [[ -s "$BRIDGE_LOG" ]]; then
      echo "--- bridge log tail ---" >&2
      tail -40 "$BRIDGE_LOG" >&2
    fi
  fi
  exit "$status"
}
trap cleanup EXIT

CODEISLAND_SOCKET_PATH="$SOCKET" \
AGENT_NOTIFIER_SKIP_STARTUP_SIDE_EFFECTS=1 \
"$APP_BIN" >"$APP_LOG" 2>&1 &
APP_PID=$!

for _ in $(seq 1 100); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    echo "app exited before HookServer became ready" >&2
    exit 1
  fi
  if [[ -S "$SOCKET" ]]; then
    break
  fi
  sleep 0.1
done

if [[ ! -S "$SOCKET" ]]; then
  echo "HookServer socket was not created: $SOCKET" >&2
  exit 1
fi

EVENT='{"hook_event_name":"SessionStart","session_id":"smoke-local-ipc","cwd":"/tmp/agent-notifier-smoke","transcript_path":"/tmp/agent-notifier-smoke.jsonl","message":"local ipc smoke"}'
printf '%s' "$EVENT" | CODEISLAND_SOCKET_PATH="$SOCKET" "$BRIDGE_BIN" --source codex >"$BRIDGE_LOG" 2>&1

python3 - "$SOCKET" <<'PY'
import json
import socket
import sys

socket_path = sys.argv[1]
payload = {
    "hook_event_name": "SessionStart",
    "session_id": "smoke-local-ipc-direct",
    "cwd": "/tmp/agent-notifier-smoke",
    "transcript_path": "/tmp/agent-notifier-smoke-direct.jsonl",
    "_source": "codex",
}

client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.settimeout(5)
client.connect(socket_path)
client.sendall(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
client.shutdown(socket.SHUT_WR)

chunks = []
while True:
    chunk = client.recv(65536)
    if not chunk:
        break
    chunks.append(chunk)

raw = b"".join(chunks).decode("utf-8")
if json.loads(raw) != {}:
    raise SystemExit(f"unexpected HookServer response: {raw!r}")
PY

echo "ok local IPC smoke: app HookServer and packaged bridge accepted non-blocking events"
