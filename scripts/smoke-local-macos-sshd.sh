#!/usr/bin/env bash
set -euo pipefail

ITERATIONS="${SMOKE_ITERATIONS:-1}"
FLAP_CYCLES="${SMOKE_FLAP_CYCLES:-1}"
SNAPSHOT_DIR="${GUI_SNAPSHOT_DIR:-}"
HOST_COUNT="${SMOKE_HOST_COUNT:-1}"
OUTAGE_HOST_INDEX="${AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX:-0}"

usage() {
  echo "usage: $0 [--iterations N] [--flap-cycles N] [--snapshot-dir DIR] [--hosts N]" >&2
}

SMOKE_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --iterations)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      ITERATIONS="$2"
      SMOKE_ARGS+=("$1" "$2")
      shift 2
      ;;
    --flap-cycles)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      FLAP_CYCLES="$2"
      SMOKE_ARGS+=("$1" "$2")
      shift 2
      ;;
    --snapshot-dir)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      SNAPSHOT_DIR="$2"
      SMOKE_ARGS+=("$1" "$2")
      shift 2
      ;;
    --hosts|--host-count)
      if [[ $# -lt 2 ]]; then
        usage
        exit 64
      fi
      HOST_COUNT="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage
      exit 64
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "local macOS sshd smoke must run on macOS" >&2
  exit 1
fi

if ! [[ "$ITERATIONS" =~ ^[0-9]+$ ]] || [[ "$ITERATIONS" -lt 1 ]]; then
  echo "--iterations must be a positive integer" >&2
  exit 64
fi

if ! [[ "$FLAP_CYCLES" =~ ^[0-9]+$ ]] || [[ "$FLAP_CYCLES" -lt 1 ]]; then
  echo "--flap-cycles must be a positive integer" >&2
  exit 64
fi

if ! [[ "$HOST_COUNT" =~ ^[0-9]+$ ]] || [[ "$HOST_COUNT" -lt 1 ]]; then
  echo "--hosts must be a positive integer" >&2
  exit 64
fi

if ! [[ "$OUTAGE_HOST_INDEX" =~ ^[0-9]+$ ]] || [[ "$OUTAGE_HOST_INDEX" -ge "$HOST_COUNT" ]]; then
  echo "AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX must select an existing local smoke host" >&2
  exit 64
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_REMOTE_APP="$SCRIPT_DIR/smoke-remote-app-ssh.sh"

if [[ ! -x "$SMOKE_REMOTE_APP" ]]; then
  echo "missing packaged-app smoke: $SMOKE_REMOTE_APP" >&2
  exit 1
fi

SSHD="$(command -v sshd || true)"
if [[ -z "$SSHD" ]]; then
  SSHD="/usr/sbin/sshd"
fi
if [[ ! -x "$SSHD" ]]; then
  echo "missing sshd binary" >&2
  exit 1
fi

if ! command -v ssh-keygen >/dev/null 2>&1; then
  echo "missing ssh-keygen" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-notifier-local-macos-sshd.XXXXXX")"
KNOWN_HOSTS="$WORK_DIR/known_hosts"
SSH_CONFIG="$WORK_DIR/ssh_config"
BREAK_SSH_ACCESS="$WORK_DIR/break-ssh-access.sh"
RESTORE_SSH_ACCESS="$WORK_DIR/restore-ssh-access.sh"
USER_NAME="$(id -un)"

PORTS=()
CLIENT_KEYS=()
HOST_KEYS=()
AUTHORIZED_KEYS_FILES=()
SSHD_CONFIGS=()
SSHD_LOGS=()
SSHD_PIDS=()
HOST_ALIASES=()

cleanup() {
  local status=$?
  stop_sshd
  if [[ "$status" -eq 0 ]]; then
    rm -rf "$WORK_DIR"
  else
    echo "local macOS sshd smoke logs kept at: $WORK_DIR" >&2
    local log
    for log in "${SSHD_LOGS[@]}"; do
      if [[ -s "$log" ]]; then
        echo "--- local sshd log tail: $(basename "$log") ---" >&2
        tail -80 "$log" >&2
      fi
    done
  fi
}
trap cleanup EXIT

start_sshd() {
  local index="$1"
  "$SSHD" -f "${SSHD_CONFIGS[$index]}" -E "${SSHD_LOGS[$index]}" -D </dev/null >/dev/null 2>&1 &
  echo "$!" >"${SSHD_PIDS[$index]}"
}

stop_sshd() {
  local pid_file
  for pid_file in "${SSHD_PIDS[@]}"; do
    if [[ -f "$pid_file" ]]; then
      kill "$(cat "$pid_file")" >/dev/null 2>&1 || true
      wait "$(cat "$pid_file")" >/dev/null 2>&1 || true
    fi
  done
}

pick_port() {
  python3 - <<'PY'
import socket

sock = socket.socket()
sock.bind(("127.0.0.1", 0))
print(sock.getsockname()[1])
sock.close()
PY
}

chmod 700 "$WORK_DIR"

for index in $(seq 0 "$((HOST_COUNT - 1))"); do
  alias_name="agent-notifier-local-smoke-$index"
  port="$(pick_port)"
  client_key="$WORK_DIR/client_ed25519_$index"
  host_key="$WORK_DIR/host_ed25519_$index"
  authorized_keys="$WORK_DIR/authorized_keys_$index"
  sshd_config="$WORK_DIR/sshd_config_$index"
  sshd_log="$WORK_DIR/sshd_$index.log"
  sshd_pid="$WORK_DIR/sshd_$index.pid"

  ssh-keygen -q -t ed25519 -N '' -f "$client_key"
  ssh-keygen -q -t ed25519 -N '' -f "$host_key"
  cp "$client_key.pub" "$authorized_keys"
  chmod 600 "$authorized_keys"

  PORTS[$index]="$port"
  CLIENT_KEYS[$index]="$client_key"
  HOST_KEYS[$index]="$host_key"
  AUTHORIZED_KEYS_FILES[$index]="$authorized_keys"
  SSHD_CONFIGS[$index]="$sshd_config"
  SSHD_LOGS[$index]="$sshd_log"
  SSHD_PIDS[$index]="$sshd_pid"
  HOST_ALIASES[$index]="$alias_name"

  cat >"$sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $host_key
PidFile $WORK_DIR/sshd_$index.pid.real
AuthorizedKeysFile $authorized_keys
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
UsePAM no
PermitRootLogin no
AllowUsers $USER_NAME
AllowTcpForwarding yes
AllowStreamLocalForwarding yes
PermitTTY no
Subsystem sftp internal-sftp
LogLevel VERBOSE
EOF

  start_sshd "$index"
done

: >"$SSH_CONFIG"
for index in "${!HOST_ALIASES[@]}"; do
  cat >>"$SSH_CONFIG" <<EOF
Host ${HOST_ALIASES[$index]}
  HostName 127.0.0.1
  User $USER_NAME
  Port ${PORTS[$index]}
  IdentityFile ${CLIENT_KEYS[$index]}
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile $KNOWN_HOSTS
  LogLevel ERROR
  BatchMode yes
  ForwardAgent no

EOF
done
chmod 600 "$SSH_CONFIG"

outage_authorized_keys="${AUTHORIZED_KEYS_FILES[$OUTAGE_HOST_INDEX]}"
cat >"$BREAK_SSH_ACCESS" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mv $(printf '%q' "$outage_authorized_keys") $(printf '%q' "$outage_authorized_keys.offline") 2>/dev/null || true
EOF

cat >"$RESTORE_SSH_ACCESS" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mv $(printf '%q' "$outage_authorized_keys.offline") $(printf '%q' "$outage_authorized_keys") 2>/dev/null || true
EOF

chmod +x "$BREAK_SSH_ACCESS" "$RESTORE_SSH_ACCESS"

for _ in $(seq 1 40); do
  reachable=1
  for alias_name in "${HOST_ALIASES[@]}"; do
    if ! ssh -F "$SSH_CONFIG" "$alias_name" 'true' >/dev/null 2>&1; then
      reachable=0
      break
    fi
  done
  if [[ "$reachable" -eq 1 ]]; then
    echo "ok local macOS sshd: started $HOST_COUNT temporary sshd instance(s)"
    AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_DOWN_COMMAND="$(printf '%q' "$BREAK_SSH_ACCESS")" \
    AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_UP_COMMAND="$(printf '%q' "$RESTORE_SSH_ACCESS")" \
    AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX="$OUTAGE_HOST_INDEX" \
      "$SMOKE_REMOTE_APP" \
      "${SMOKE_ARGS[@]}" \
      --ssh-arg=-F \
      --ssh-arg="$SSH_CONFIG" \
      "${HOST_ALIASES[@]}"
    echo "ok local macOS sshd smoke: packaged app remote path validated through $HOST_COUNT temporary local sshd instance(s)"
    exit 0
  fi
  sleep 0.25
done

echo "local macOS sshd did not become reachable for all $HOST_COUNT instance(s)" >&2
exit 1
