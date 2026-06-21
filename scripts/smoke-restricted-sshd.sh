#!/usr/bin/env bash
set -euo pipefail

RUN_APP_SPOOL_SMOKE=0

usage() {
  echo "usage: $0 [--app-spool-smoke] <base-ssh-host-or-alias>" >&2
  echo "example: $0 --app-spool-smoke anydev" >&2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-spool-smoke)
      RUN_APP_SPOOL_SMOKE=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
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

if [[ $# -ne 1 ]]; then
  usage
  exit 64
fi

BASE_HOST="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VALIDATOR="$SCRIPT_DIR/validate-remote-ssh.py"

if [[ ! -x "$VALIDATOR" ]]; then
  echo "missing validator: $VALIDATOR" >&2
  exit 1
fi

LOCAL_TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-notifier-restricted-sshd.XXXXXX")"
CLIENT_KEY="$LOCAL_TMP/client_ed25519"
KNOWN_HOSTS="$LOCAL_TMP/known_hosts"
REMOTE_TMP_DIRS=()

cleanup() {
  local tmp
  for tmp in "${REMOTE_TMP_DIRS[@]}"; do
    if [[ -n "$tmp" ]]; then
      ssh "$BASE_HOST" "if [ -f $(printf '%q' "$tmp/launcher.pid") ]; then kill \$(cat $(printf '%q' "$tmp/launcher.pid")) >/dev/null 2>&1 || true; fi; rm -rf $(printf '%q' "$tmp")" >/dev/null 2>&1 || true
    fi
  done
  rm -rf "$LOCAL_TMP"
}
trap cleanup EXIT

REMOTE_SSHD="$(ssh "$BASE_HOST" 'command -v sshd')"
REMOTE_USER="$(ssh "$BASE_HOST" 'id -un')"
ssh-keygen -q -t ed25519 -N '' -f "$CLIENT_KEY"

pick_port() {
  python3 - <<'PY'
import random
print(random.randint(42000, 62000))
PY
}

write_remote_config() {
  local remote_tmp="$1"
  local port="$2"
  local profile="$3"
  local allow_tcp="$4"
  local allow_stream="$5"

  ssh "$BASE_HOST" "python3 - $(printf '%q' "$remote_tmp") $(printf '%q' "$port") $(printf '%q' "$profile") $(printf '%q' "$allow_tcp") $(printf '%q' "$allow_stream") $(printf '%q' "$REMOTE_USER")" <<'PY'
import pathlib
import sys

remote_tmp, port, profile, allow_tcp, allow_stream, user = sys.argv[1:]
root = pathlib.Path(remote_tmp)
config = root / "sshd_config"
config.write_text(
    "\n".join(
        [
            f"Port {port}",
            "ListenAddress 127.0.0.1",
            f"HostKey {root / 'host_ed25519'}",
            f"PidFile {root / 'sshd.pid'}",
            f"AuthorizedKeysFile {root / 'authorized_keys'}",
            "StrictModes no",
            "PasswordAuthentication no",
            "KbdInteractiveAuthentication no",
            "ChallengeResponseAuthentication no",
            "PubkeyAuthentication yes",
            "UsePAM no",
            "PermitRootLogin no",
            f"AllowUsers {user}",
            f"AllowTcpForwarding {allow_tcp}",
            f"AllowStreamLocalForwarding {allow_stream}",
            "PermitTTY no",
            "Subsystem sftp internal-sftp",
            "LogLevel VERBOSE",
            "",
        ]
    )
)
(root / "profile").write_text(profile + "\n")
PY
}

start_profile() {
  local profile="$1"
  local allow_tcp="$2"
  local allow_stream="$3"
  local remote_tmp
  local port

  remote_tmp="$(ssh "$BASE_HOST" 'mktemp -d /tmp/agent-notifier-restricted-sshd.XXXXXX')"
  port="$(pick_port)"

  scp -q "$CLIENT_KEY.pub" "$BASE_HOST:$remote_tmp/authorized_keys"
  ssh "$BASE_HOST" "ssh-keygen -q -t ed25519 -N '' -f $(printf '%q' "$remote_tmp/host_ed25519")"
  write_remote_config "$remote_tmp" "$port" "$profile" "$allow_tcp" "$allow_stream"
  ssh "$BASE_HOST" "cd $(printf '%q' "$remote_tmp") && $(printf '%q' "$REMOTE_SSHD") -f $(printf '%q' "$remote_tmp/sshd_config") -E $(printf '%q' "$remote_tmp/sshd.log") -D </dev/null >/dev/null 2>&1 & echo \$! > $(printf '%q' "$remote_tmp/launcher.pid")"

  for _ in $(seq 1 30); do
    if ssh \
      -o BatchMode=yes \
      -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile="$KNOWN_HOSTS" \
      -o IdentitiesOnly=yes \
      -J "$BASE_HOST" \
      -p "$port" \
      -i "$CLIENT_KEY" \
      "$REMOTE_USER@127.0.0.1" \
      'true' >/dev/null 2>&1; then
      echo "$remote_tmp $port"
      return 0
    fi
    sleep 0.2
  done

  echo "nested sshd did not become reachable for profile $profile on $BASE_HOST:$port" >&2
  ssh "$BASE_HOST" "cat $(printf '%q' "$remote_tmp/sshd.log")" >&2 || true
  return 1
}

run_validator() {
  local profile="$1"
  local port="$2"

  "$VALIDATOR" \
    --expect-forwarding "$profile" \
    --ssh-arg=-J \
    --ssh-arg="$BASE_HOST" \
    --ssh-arg=-p \
    --ssh-arg="$port" \
    --ssh-arg=-i \
    --ssh-arg="$CLIENT_KEY" \
    --ssh-arg=-o \
    --ssh-arg=StrictHostKeyChecking=no \
    --ssh-arg=-o \
    --ssh-arg="UserKnownHostsFile=$KNOWN_HOSTS" \
    --ssh-arg=-o \
    --ssh-arg=IdentitiesOnly=yes \
    "$REMOTE_USER@127.0.0.1"
}

run_app_spool_smoke() {
  local port="$1"

  "$SCRIPT_DIR/smoke-remote-app-ssh.sh" \
    --manager-spool-only \
    --ssh-arg=-J \
    --ssh-arg="$BASE_HOST" \
    --ssh-arg=-p \
    --ssh-arg="$port" \
    --ssh-arg=-i \
    --ssh-arg="$CLIENT_KEY" \
    --ssh-arg=-o \
    --ssh-arg=StrictHostKeyChecking=no \
    --ssh-arg=-o \
    --ssh-arg="UserKnownHostsFile=$KNOWN_HOSTS" \
    --ssh-arg=-o \
    --ssh-arg=IdentitiesOnly=yes \
    "$REMOTE_USER@127.0.0.1"
}

read -r tcp_tmp tcp_port <<<"$(start_profile "tcp-only" "yes" "no")"
REMOTE_TMP_DIRS+=("$tcp_tmp")
echo "ok restricted sshd: started tcp-only profile at $BASE_HOST:$tcp_port ($tcp_tmp)"
run_validator "tcp-only" "$tcp_port"

read -r spool_tmp spool_port <<<"$(start_profile "spool-only" "no" "no")"
REMOTE_TMP_DIRS+=("$spool_tmp")
echo "ok restricted sshd: started spool-only profile at $BASE_HOST:$spool_port ($spool_tmp)"
run_validator "spool-only" "$spool_port"

if [[ "$RUN_APP_SPOOL_SMOKE" == "1" ]]; then
  echo "ok restricted sshd: running packaged App RemoteManager spool-only smoke through $BASE_HOST:$spool_port"
  run_app_spool_smoke "$spool_port"
fi

echo "ok restricted sshd smoke: tcp-only and spool-only profiles validated through $BASE_HOST"
