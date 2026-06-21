#!/usr/bin/env bash
set -euo pipefail

ROUNDS="${SOAK_ROUNDS:-3}"
ITERATIONS="${SOAK_ITERATIONS:-1}"
FLAP_CYCLES="${SOAK_FLAP_CYCLES:-1}"
SLEEP_WAKE_PAUSE_SECONDS="${SOAK_SLEEP_WAKE_PAUSE_SECONDS:-0}"
INTERVAL_SECONDS="${SOAK_INTERVAL_SECONDS:-60}"
REPORT_DIR="${SOAK_REPORT_DIR:-}"
SNAPSHOT_DIR="${SOAK_SNAPSHOT_DIR:-}"
SNAPSHOTS=1
RUN_VALIDATOR=1
FACTS_ONLY=0
KEEP_GOING=0
REQUIRE_SLEEP_WAKE=0
REQUIRE_OUTAGE=0
REQUIRE_REMOTE_MAC=0
OUTAGE_DOWN_COMMAND="${AGENT_NOTIFIER_SOAK_SSH_OUTAGE_DOWN_COMMAND:-}"
OUTAGE_UP_COMMAND="${AGENT_NOTIFIER_SOAK_SSH_OUTAGE_UP_COMMAND:-}"
OUTAGE_HOST_INDEX="${AGENT_NOTIFIER_SOAK_SSH_OUTAGE_HOST_INDEX:-0}"
SSH_ARGS=()

usage() {
  cat >&2 <<'EOF'
usage: scripts/soak-remote-ssh.sh [options] <ssh-host-or-alias> [more-hosts...]

Runs a repeatable SSH-first soak against real SSH hosts and stores a report.

Options:
  --rounds N              Number of packaged-app smoke rounds (default: 3)
  --iterations N          Iterations per smoke round (default: 1)
  --flap-cycles N         Tunnel flap cycles per smoke round (default: 1)
  --sleep-wake-pause SEC  Pause each packaged-app smoke after remote hosts are
                          healthy, so you can sleep/wake this Mac with live SSH
                          tunnels still running (default: 0)
  --interval SECONDS      Sleep between rounds (default: 60)
  --report-dir DIR        Report directory (default: .build/remote-ssh-soak-<timestamp>)
  --snapshot-dir DIR      Screenshot root (default: <report-dir>/snapshots)
  --no-snapshots          Do not request GUI screenshots from the smoke
  --skip-validator        Skip scripts/validate-remote-ssh.py preflight
  --facts-only            Stop after SSH host facts and remote Mac gate;
                          do not run validator, packaged-app smoke, or pmset
  --ssh-arg ARG           Extra argument passed to ssh by validator and smoke
  --outage-down COMMAND   Local command that breaks SSH/network access
  --outage-up COMMAND     Local command that restores SSH/network access
  --outage-host-index N   Host index for the outage check (default: 0)
  --require-outage        Fail unless outage down/up commands are provided
  --require-remote-mac    Fail unless at least one non-loopback SSH target
                          reports uname -s as Darwin
  --require-sleep-wake    Fail unless local pmset shows Sleep and Wake/DarkWake
                          events after this soak started
  --keep-going            Continue later rounds after a failed step
  --help                  Show this message

The outage commands are optional and are executed with /bin/bash -lc by the
underlying packaged-app smoke. Use them only for controlled VPN/network tests.
Use --require-outage for a report that must include a real outage sample. Use
--require-sleep-wake when you will actually sleep and wake this Mac during the
run; old pmset entries and "Wake Lock" assertions do not count.
Use --require-remote-mac when the evidence must include a separate macOS SSH
target; localhost, 127.x, and ::1 aliases are treated as loopback and fail that
gate even if they report Darwin.
Use --facts-only to audit SSH aliases before starting the packaged app.
Combine --require-sleep-wake with --sleep-wake-pause so the real sleep/wake
happens while the packaged app still has healthy remote SSH hosts connected.
EOF
}

need_value() {
  local option="$1"
  local value="${2:-}"
  if [[ -z "$value" || "$value" == --* ]]; then
    echo "$option requires a value" >&2
    exit 64
  fi
}

is_zero_duration() {
  [[ "$1" =~ ^0+([.][0]+)?$ ]]
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds)
      need_value "$1" "${2:-}"
      ROUNDS="$2"
      shift 2
      ;;
    --iterations)
      need_value "$1" "${2:-}"
      ITERATIONS="$2"
      shift 2
      ;;
    --flap-cycles)
      need_value "$1" "${2:-}"
      FLAP_CYCLES="$2"
      shift 2
      ;;
    --sleep-wake-pause)
      need_value "$1" "${2:-}"
      SLEEP_WAKE_PAUSE_SECONDS="$2"
      shift 2
      ;;
    --interval)
      need_value "$1" "${2:-}"
      INTERVAL_SECONDS="$2"
      shift 2
      ;;
    --report-dir)
      need_value "$1" "${2:-}"
      REPORT_DIR="$2"
      shift 2
      ;;
    --snapshot-dir)
      need_value "$1" "${2:-}"
      SNAPSHOT_DIR="$2"
      shift 2
      ;;
    --no-snapshots)
      SNAPSHOTS=0
      shift
      ;;
    --skip-validator)
      RUN_VALIDATOR=0
      shift
      ;;
    --facts-only)
      FACTS_ONLY=1
      RUN_VALIDATOR=0
      SNAPSHOTS=0
      shift
      ;;
    --ssh-arg)
      need_value "$1" "${2:-}"
      SSH_ARGS+=("$2")
      shift 2
      ;;
    --ssh-arg=*)
      SSH_ARGS+=("${1#--ssh-arg=}")
      shift
      ;;
    --outage-down)
      need_value "$1" "${2:-}"
      OUTAGE_DOWN_COMMAND="$2"
      shift 2
      ;;
    --outage-up)
      need_value "$1" "${2:-}"
      OUTAGE_UP_COMMAND="$2"
      shift 2
      ;;
    --outage-host-index)
      need_value "$1" "${2:-}"
      OUTAGE_HOST_INDEX="$2"
      shift 2
      ;;
    --require-outage)
      REQUIRE_OUTAGE=1
      shift
      ;;
    --require-remote-mac)
      REQUIRE_REMOTE_MAC=1
      shift
      ;;
    --require-sleep-wake)
      REQUIRE_SLEEP_WAKE=1
      shift
      ;;
    --keep-going)
      KEEP_GOING=1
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

HOSTS=("$@")

if ! [[ "$ROUNDS" =~ ^[0-9]+$ ]] || [[ "$ROUNDS" -lt 1 ]]; then
  echo "--rounds must be a positive integer" >&2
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

if ! [[ "$INTERVAL_SECONDS" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  echo "--interval must be a non-negative number" >&2
  exit 64
fi

if ! [[ "$OUTAGE_HOST_INDEX" =~ ^[0-9]+$ ]] || [[ "$OUTAGE_HOST_INDEX" -ge "${#HOSTS[@]}" ]]; then
  echo "--outage-host-index must select an existing host" >&2
  exit 64
fi

if [[ -n "$OUTAGE_DOWN_COMMAND" || -n "$OUTAGE_UP_COMMAND" ]]; then
  if [[ -z "$OUTAGE_DOWN_COMMAND" || -z "$OUTAGE_UP_COMMAND" ]]; then
    echo "--outage-down and --outage-up must be provided together" >&2
    exit 64
  fi
fi

if [[ "$REQUIRE_OUTAGE" -eq 1 && -z "$OUTAGE_DOWN_COMMAND" ]]; then
  echo "--require-outage requires --outage-down and --outage-up" >&2
  exit 64
fi

if [[ "$FACTS_ONLY" -eq 1 ]]; then
  if [[ "$REQUIRE_OUTAGE" -eq 1 || "$REQUIRE_SLEEP_WAKE" -eq 1 || -n "$OUTAGE_DOWN_COMMAND" ]] || ! is_zero_duration "$SLEEP_WAKE_PAUSE_SECONDS"; then
    echo "--facts-only cannot satisfy outage or sleep/wake gates" >&2
    exit 64
  fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VALIDATOR="$SCRIPT_DIR/validate-remote-ssh.py"
PMSET_VALIDATOR="$SCRIPT_DIR/validate-pmset-sleep-wake.py"
SMOKE="$SCRIPT_DIR/smoke-remote-app-ssh.sh"

if [[ ! -x "$VALIDATOR" ]]; then
  echo "missing validator: $VALIDATOR" >&2
  exit 1
fi
if [[ ! -f "$PMSET_VALIDATOR" ]]; then
  echo "missing pmset validator: $PMSET_VALIDATOR" >&2
  exit 1
fi
if [[ ! -x "$SMOKE" ]]; then
  echo "missing packaged-app smoke: $SMOKE" >&2
  exit 1
fi

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -z "$REPORT_DIR" ]]; then
  REPORT_DIR="$REPO_ROOT/.build/remote-ssh-soak-$RUN_ID"
fi
mkdir -p "$REPORT_DIR"
REPORT_DIR="$(cd "$REPORT_DIR" && pwd)"

if [[ -z "$SNAPSHOT_DIR" ]]; then
  SNAPSHOT_DIR="$REPORT_DIR/snapshots"
fi
if [[ "$SNAPSHOTS" -eq 1 ]]; then
  mkdir -p "$SNAPSHOT_DIR"
  SNAPSHOT_DIR="$(cd "$SNAPSHOT_DIR" && pwd)"
fi

SUMMARY="$REPORT_DIR/summary.tsv"
HOST_FACTS="$REPORT_DIR/host-facts.tsv"
MANIFEST="$REPORT_DIR/manifest.txt"
REPORT="$REPORT_DIR/report.md"
EVIDENCE="$REPORT_DIR/evidence.json"
: >"$SUMMARY"
printf 'index\thost\tssh_target\tremote_hostname\tuname_s\tuname_m\tuname_r\tsw_vers_product_version\tloopback_target\tremote_mac_candidate\tpreflight_status\n' >"$HOST_FACTS"
SOAK_STARTED_EPOCH="$(date +%s)"

quote_command() {
  printf '%q ' "$@"
}

safe_name() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '-'
}

tsv_cell() {
  printf '%s' "${1:-unknown}" | tr '\t\r\n' '   '
}

extract_fact() {
  local key="$1"
  local file="$2"
  awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null || true
}

resolve_ssh_target() {
  local host="$1"
  local output
  local ssh_cmd=(ssh)
  if ((${#SSH_ARGS[@]} > 0)); then
    ssh_cmd+=("${SSH_ARGS[@]}")
  fi
  ssh_cmd+=(-G "$host")
  output="$("${ssh_cmd[@]}" 2>/dev/null | awk 'tolower($1) == "hostname" { print $2; exit }')" || true
  if [[ -n "$output" ]]; then
    printf '%s' "$output"
  else
    printf '%s' "$host"
  fi
}

is_loopback_target() {
  local target
  target="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$target" in
    localhost|localhost.*|127.*|::1|0.0.0.0)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

record_host_facts() {
  local index="$1"
  local host="$2"
  local log_path="$3"
  local preflight_status="$4"
  local ssh_target
  local remote_hostname
  local uname_s
  local uname_m
  local uname_r
  local sw_vers_product_version
  local loopback_target="no"
  local remote_mac_candidate="no"
  local preflight_label="fail"

  ssh_target="$(resolve_ssh_target "$host")"
  remote_hostname="$(extract_fact hostname "$log_path")"
  uname_s="$(extract_fact uname_s "$log_path")"
  uname_m="$(extract_fact uname_m "$log_path")"
  uname_r="$(extract_fact uname_r "$log_path")"
  sw_vers_product_version="$(extract_fact sw_vers_product_version "$log_path")"

  if [[ "$preflight_status" -eq 0 ]]; then
    preflight_label="pass"
  fi
  if is_loopback_target "$ssh_target"; then
    loopback_target="yes"
  fi
  if [[ "$preflight_status" -eq 0 && "$uname_s" == "Darwin" && "$loopback_target" == "no" ]]; then
    remote_mac_candidate="yes"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(tsv_cell "$index")" \
    "$(tsv_cell "$host")" \
    "$(tsv_cell "$ssh_target")" \
    "$(tsv_cell "${remote_hostname:-unknown}")" \
    "$(tsv_cell "${uname_s:-unknown}")" \
    "$(tsv_cell "${uname_m:-unknown}")" \
    "$(tsv_cell "${uname_r:-unknown}")" \
    "$(tsv_cell "${sw_vers_product_version:-n/a}")" \
    "$loopback_target" \
    "$remote_mac_candidate" \
    "$preflight_label" >>"$HOST_FACTS"
}

remote_mac_candidate_count() {
  awk -F '\t' 'NR > 1 && $10 == "yes" { count++ } END { print count + 0 }' "$HOST_FACTS" 2>/dev/null || echo 0
}

append_manifest() {
  {
    echo "run_id=$RUN_ID"
    echo "repo=$REPO_ROOT"
    echo "started_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "git_head=$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo "git_dirty=$(git -C "$REPO_ROOT" status --short 2>/dev/null | wc -l | tr -d ' ')"
    echo "rounds=$ROUNDS"
    echo "iterations=$ITERATIONS"
    echo "flap_cycles=$FLAP_CYCLES"
    echo "sleep_wake_pause_seconds=$SLEEP_WAKE_PAUSE_SECONDS"
    echo "interval_seconds=$INTERVAL_SECONDS"
    echo "facts_only=$([[ "$FACTS_ONLY" -eq 1 ]] && echo yes || echo no)"
    echo "snapshots=$SNAPSHOTS"
    echo "snapshot_dir=$([[ "$SNAPSHOTS" -eq 1 ]] && echo "$SNAPSHOT_DIR" || echo disabled)"
    echo "outage_host_index=$OUTAGE_HOST_INDEX"
    echo "outage_enabled=$([[ -n "$OUTAGE_DOWN_COMMAND" ]] && echo yes || echo no)"
    echo "require_outage=$([[ "$REQUIRE_OUTAGE" -eq 1 ]] && echo yes || echo no)"
    echo "require_remote_mac=$([[ "$REQUIRE_REMOTE_MAC" -eq 1 ]] && echo yes || echo no)"
    echo "require_sleep_wake=$([[ "$REQUIRE_SLEEP_WAKE" -eq 1 ]] && echo yes || echo no)"
    echo "soak_started_epoch=$SOAK_STARTED_EPOCH"
    echo "host_facts=$HOST_FACTS"
    echo "hosts=${HOSTS[*]}"
    printf 'ssh_args='
    if ((${#SSH_ARGS[@]} > 0)); then
      quote_command "${SSH_ARGS[@]}"
    fi
    echo
  } >"$MANIFEST"
}

write_report() {
  local status="$1"
  local remote_mac_gate="not required"
  local remote_mac_candidates
  remote_mac_candidates="$(remote_mac_candidate_count)"
  if [[ "$REQUIRE_REMOTE_MAC" -eq 1 ]]; then
    if [[ "$remote_mac_candidates" -gt 0 ]]; then
      remote_mac_gate="passed"
    else
      remote_mac_gate="failed"
    fi
  fi
  {
    echo "# Agent Notifier Remote SSH Soak Report"
    echo
    echo "- Status: $status"
    echo "- Run ID: $RUN_ID"
    echo "- Started UTC: $(grep '^started_utc=' "$MANIFEST" | cut -d= -f2-)"
    echo "- Finished UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "- Hosts: ${HOSTS[*]}"
    echo "- Rounds: $ROUNDS"
    echo "- Iterations per round: $ITERATIONS"
    echo "- Flap cycles per round: $FLAP_CYCLES"
    echo "- Sleep/wake pause seconds: $SLEEP_WAKE_PAUSE_SECONDS"
    echo "- Facts only: $([[ "$FACTS_ONLY" -eq 1 ]] && echo yes || echo no)"
    echo "- Outage enabled: $([[ -n "$OUTAGE_DOWN_COMMAND" ]] && echo yes || echo no)"
    echo "- Require outage: $([[ "$REQUIRE_OUTAGE" -eq 1 ]] && echo yes || echo no)"
    echo "- Require remote Mac: $([[ "$REQUIRE_REMOTE_MAC" -eq 1 ]] && echo yes || echo no)"
    echo "- Remote Mac gate: $remote_mac_gate ($remote_mac_candidates candidate(s))"
    echo "- Require sleep/wake: $([[ "$REQUIRE_SLEEP_WAKE" -eq 1 ]] && echo yes || echo no)"
    echo "- Snapshots: $([[ "$SNAPSHOTS" -eq 1 ]] && echo "$SNAPSHOT_DIR" || echo disabled)"
    echo
    echo "## Host Facts"
    echo
    if [[ -s "$HOST_FACTS" ]] && [[ "$(wc -l <"$HOST_FACTS" | tr -d ' ')" -gt 1 ]]; then
      echo '| Index | Host | SSH target | Remote hostname | OS | Arch | Kernel | macOS | Loopback target | Remote Mac candidate | Preflight |'
      echo '| ---: | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |'
      tail -n +2 "$HOST_FACTS" | while IFS=$'\t' read -r index host ssh_target remote_hostname uname_s uname_m uname_r sw_vers_product_version loopback_target remote_mac_candidate preflight_status; do
        echo "| $index | \`$host\` | \`$ssh_target\` | \`$remote_hostname\` | $uname_s | $uname_m | $uname_r | $sw_vers_product_version | $loopback_target | $remote_mac_candidate | $preflight_status |"
      done
    else
      echo "No host facts were recorded."
    fi
    echo
    echo "## Steps"
    echo
    if [[ -s "$SUMMARY" ]]; then
      echo '| Step | Status | Seconds | Log |'
      echo '| --- | --- | ---: | --- |'
      while IFS=$'\t' read -r step step_status seconds log_name; do
        echo "| \`$step\` | $step_status | $seconds | [$log_name]($log_name) |"
      done <"$SUMMARY"
    else
      echo "No steps were recorded."
    fi
  } >"$REPORT"
}

write_evidence_json() {
  local status="$1"
  python3 - "$status" "$REPORT_DIR" "$MANIFEST" "$HOST_FACTS" "$SUMMARY" "$REPORT" "$EVIDENCE" <<'PY'
import csv
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

status, report_dir, manifest_path, host_facts_path, summary_path, report_path, evidence_path = sys.argv[1:8]
report_dir = Path(report_dir)
manifest_path = Path(manifest_path)
host_facts_path = Path(host_facts_path)
summary_path = Path(summary_path)
report_path = Path(report_path)
evidence_path = Path(evidence_path)


def parse_key_value(path):
    values = {}
    if not path.is_file():
        return values
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line and "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    return values


def parse_tsv(path):
    if not path.is_file():
        return []
    with path.open("r", encoding="utf-8", errors="replace", newline="") as file:
        return list(csv.DictReader(file, dialect="excel-tab"))


def parse_summary(path):
    rows = []
    if not path.is_file():
        return rows
    with path.open("r", encoding="utf-8", errors="replace", newline="") as file:
        reader = csv.reader(file, dialect="excel-tab")
        for row in reader:
            if len(row) < 4:
                continue
            rows.append(
                {
                    "step": row[0],
                    "status": row[1],
                    "seconds": row[2],
                    "log": row[3],
                }
            )
    return rows


def truthy(value):
    return str(value).strip().lower() in {"1", "yes", "true"}


def has_passed_step(rows, prefix):
    return any(row.get("status") == "pass" and row.get("step", "").startswith(prefix) for row in rows)


def step_log_paths(rows, prefix):
    paths = []
    for row in rows:
        if not row.get("step", "").startswith(prefix):
            continue
        log = row.get("log", "")
        if log:
            paths.append(report_dir / log)
    return paths


manifest = parse_key_value(manifest_path)
host_facts = parse_tsv(host_facts_path)
steps = parse_summary(summary_path)
host_count = len(host_facts) if host_facts else len(manifest.get("hosts", "").split())
remote_mac_candidates = sum(1 for row in host_facts if row.get("remote_mac_candidate") == "yes")
snapshot_dir = manifest.get("snapshot_dir", "")

combined_smoke_logs = "\n".join(
    path.read_text(encoding="utf-8", errors="replace")
    for path in step_log_paths(steps, "packaged-app-smoke-round-")
    if path.is_file()
)
outage_patterns = (
    re.compile(r"SSH access available .*outage-\d+-before"),
    re.compile(r"SSH access unavailable .*outage-\d+-down"),
    re.compile(r"SSH access available .*outage-\d+-restored"),
    re.compile(r"RemoteManager recovered .* after SSH access outage"),
)

coverage = {
    "multi_host": status == "passed" and host_count >= 2 and has_passed_step(steps, "packaged-app-smoke-round-"),
    "remote_mac": status == "passed" and remote_mac_candidates > 0,
    "sleep_wake": (
        status == "passed"
        and manifest.get("require_sleep_wake") == "yes"
        and has_passed_step(steps, "require-sleep-wake-after-start")
    ),
    "outage": (
        status == "passed"
        and manifest.get("require_outage") == "yes"
        and manifest.get("outage_enabled") == "yes"
        and has_passed_step(steps, "packaged-app-smoke-round-")
        and all(pattern.search(combined_smoke_logs) for pattern in outage_patterns)
    ),
    "gui_snapshots": (
        status == "passed"
        and truthy(manifest.get("snapshots", ""))
        and snapshot_dir
        and snapshot_dir != "disabled"
        and any(Path(snapshot_dir).glob("**/*.png"))
    ),
}

generated_utc = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
payload = {
    "schema": "agent-notifier.remote-ssh-soak.evidence.v1",
    "status": status,
    "generated_utc": generated_utc,
    "run": {
        "run_id": manifest.get("run_id", ""),
        "started_utc": manifest.get("started_utc", ""),
        "finished_utc": generated_utc,
        "repo": manifest.get("repo", ""),
        "git_head": manifest.get("git_head", ""),
        "git_dirty": manifest.get("git_dirty", ""),
        "hosts": manifest.get("hosts", "").split(),
        "rounds": manifest.get("rounds", ""),
        "iterations": manifest.get("iterations", ""),
        "flap_cycles": manifest.get("flap_cycles", ""),
        "sleep_wake_pause_seconds": manifest.get("sleep_wake_pause_seconds", ""),
        "facts_only": manifest.get("facts_only", ""),
        "snapshots": manifest.get("snapshots", ""),
        "snapshot_dir": snapshot_dir,
        "outage_enabled": manifest.get("outage_enabled", ""),
        "require_outage": manifest.get("require_outage", ""),
        "require_remote_mac": manifest.get("require_remote_mac", ""),
        "require_sleep_wake": manifest.get("require_sleep_wake", ""),
    },
    "host_count": host_count,
    "remote_mac_candidates": remote_mac_candidates,
    "host_facts": host_facts,
    "steps": steps,
    "coverage": coverage,
    "artifacts": {
        "manifest": str(manifest_path),
        "host_facts": str(host_facts_path),
        "summary": str(summary_path),
        "report": str(report_path),
        "evidence": str(evidence_path),
    },
}

tmp_path = evidence_path.with_name(evidence_path.name + ".tmp")
tmp_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
tmp_path.replace(evidence_path)
PY
}

run_step() {
  local name="$1"
  shift
  local log_name
  log_name="$(safe_name "$name").log"
  local log_path="$REPORT_DIR/$log_name"
  local started
  local finished
  local status
  local seconds

  echo "==> $name"
  {
    echo "$ $(quote_command "$@")"
    echo
  } >"$log_path"

  started="$(date +%s)"
  set +e
  "$@" >>"$log_path" 2>&1
  status=$?
  set -e
  finished="$(date +%s)"
  seconds=$((finished - started))

  if [[ "$status" -eq 0 ]]; then
    printf '%s\tpass\t%s\t%s\n' "$name" "$seconds" "$log_name" >>"$SUMMARY"
    echo "ok $name (${seconds}s)"
    return 0
  fi

  printf '%s\tfail\t%s\t%s\n' "$name" "$seconds" "$log_name" >>"$SUMMARY"
  echo "failed $name (${seconds}s); log: $log_path" >&2
  tail -80 "$log_path" >&2 || true
  return "$status"
}

append_manifest
write_report "running"
write_evidence_json "running"

FAILURES=0

for index in "${!HOSTS[@]}"; do
  host="${HOSTS[$index]}"
  preflight_step="preflight-host-$index-$(safe_name "$host")"
  preflight_log="$REPORT_DIR/$(safe_name "$preflight_step").log"
  preflight_cmd=(ssh)
  if ((${#SSH_ARGS[@]} > 0)); then
    preflight_cmd+=("${SSH_ARGS[@]}")
  fi
  preflight_cmd+=(-o ClearAllForwardings=yes)
  preflight_cmd+=(
    "$host"
    'printf "hostname=%s\n" "$(hostname 2>/dev/null || printf unknown)"; printf "uname_s=%s\n" "$(uname -s 2>/dev/null || printf unknown)"; printf "uname_m=%s\n" "$(uname -m 2>/dev/null || printf unknown)"; printf "uname_r=%s\n" "$(uname -r 2>/dev/null || printf unknown)"; printf "uname_a="; uname -a 2>/dev/null || printf unknown; if command -v sw_vers >/dev/null 2>&1; then printf "sw_vers_product_version=%s\n" "$(sw_vers -productVersion 2>/dev/null || printf unknown)"; sw_vers || true; else printf "sw_vers_product_version=n/a\n"; fi; command -v python3; python3 --version'
  )
  if run_step "$preflight_step" "${preflight_cmd[@]}"; then
    preflight_status=0
  else
    preflight_status=$?
    FAILURES=$((FAILURES + 1))
    if [[ "$KEEP_GOING" -ne 1 ]]; then
      record_host_facts "$index" "$host" "$preflight_log" "$preflight_status"
      write_report "failed"
      write_evidence_json "failed"
      exit 1
    fi
  fi
  record_host_facts "$index" "$host" "$preflight_log" "$preflight_status"
done

if [[ "$REQUIRE_REMOTE_MAC" -eq 1 ]]; then
  if ! run_step "require-remote-mac-host" \
    /bin/bash -lc 'facts="$1"; awk -F "\t" '"'"'NR == 1 { next } $10 == "yes" { found = 1; printf "remote mac candidate: host=%s target=%s hostname=%s os=%s macos=%s\n", $2, $3, $4, $5, $8 } END { if (found) exit 0; print "no non-loopback Darwin SSH host found" > "/dev/stderr"; exit 1 }'"'"' "$facts"' _ "$HOST_FACTS"; then
    FAILURES=$((FAILURES + 1))
    if [[ "$KEEP_GOING" -ne 1 ]]; then
      write_report "failed"
      write_evidence_json "failed"
      exit 1
    fi
  fi
fi

if [[ "$FACTS_ONLY" -eq 1 ]]; then
  if [[ "$FAILURES" -eq 0 ]]; then
    write_report "passed"
    write_evidence_json "passed"
    echo "ok remote SSH host facts report: $REPORT"
  else
    write_report "failed"
    write_evidence_json "failed"
    echo "remote SSH host facts completed with $FAILURES failure(s): $REPORT" >&2
    exit 1
  fi
  exit 0
fi

VALIDATOR_ARGS=()
SMOKE_SSH_ARGS=()
if ((${#SSH_ARGS[@]} > 0)); then
  for arg in "${SSH_ARGS[@]}"; do
    VALIDATOR_ARGS+=("--ssh-arg" "$arg")
    SMOKE_SSH_ARGS+=("--ssh-arg" "$arg")
  done
fi

if [[ "$RUN_VALIDATOR" -eq 1 ]]; then
  validator_cmd=("$VALIDATOR")
  if ((${#VALIDATOR_ARGS[@]} > 0)); then
    validator_cmd+=("${VALIDATOR_ARGS[@]}")
  fi
  validator_cmd+=("${HOSTS[@]}")
  if ! run_step "transport-validator-all" "${validator_cmd[@]}"; then
    FAILURES=$((FAILURES + 1))
    if [[ "$KEEP_GOING" -ne 1 ]]; then
      write_report "failed"
      write_evidence_json "failed"
      exit 1
    fi
  fi
fi

for round in $(seq 1 "$ROUNDS"); do
  round_args=(
    "--iterations" "$ITERATIONS"
    "--flap-cycles" "$FLAP_CYCLES"
  )
  if ! is_zero_duration "$SLEEP_WAKE_PAUSE_SECONDS"; then
    round_args+=("--sleep-wake-pause" "$SLEEP_WAKE_PAUSE_SECONDS")
  fi
  if [[ "$SNAPSHOTS" -eq 1 ]]; then
    mkdir -p "$SNAPSHOT_DIR/round-$round"
    round_args+=("--snapshot-dir" "$SNAPSHOT_DIR/round-$round")
  fi

  env_args=()
  if [[ -n "$OUTAGE_DOWN_COMMAND" ]]; then
    env_args+=(
      "AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_DOWN_COMMAND=$OUTAGE_DOWN_COMMAND"
      "AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_UP_COMMAND=$OUTAGE_UP_COMMAND"
      "AGENT_NOTIFIER_SMOKE_SSH_OUTAGE_HOST_INDEX=$OUTAGE_HOST_INDEX"
    )
  fi

  smoke_cmd=(env)
  if ((${#env_args[@]} > 0)); then
    smoke_cmd+=("${env_args[@]}")
  fi
  smoke_cmd+=("$SMOKE")
  if ((${#SMOKE_SSH_ARGS[@]} > 0)); then
    smoke_cmd+=("${SMOKE_SSH_ARGS[@]}")
  fi
  smoke_cmd+=("${round_args[@]}" "${HOSTS[@]}")

  if ! run_step "packaged-app-smoke-round-$round" \
    "${smoke_cmd[@]}"; then
    FAILURES=$((FAILURES + 1))
    if [[ "$KEEP_GOING" -ne 1 ]]; then
      write_report "failed"
      write_evidence_json "failed"
      exit 1
    fi
  fi

  if [[ "$round" -lt "$ROUNDS" ]]; then
    sleep "$INTERVAL_SECONDS"
  fi
done

if [[ "$(uname -s)" == "Darwin" ]]; then
  PMSET_LOG_PATH="$REPORT_DIR/local-pmset-sleep-wake-log.log"
  run_step "local-pmset-sleep-wake-log" \
    /bin/bash -lc "pmset -g log | awk '\$4 == \"Sleep\" || \$4 == \"Wake\" || \$4 == \"DarkWake\" {print}' | tail -400 || true" || true

  if [[ "$REQUIRE_SLEEP_WAKE" -eq 1 ]]; then
    if ! run_step "require-sleep-wake-after-start" \
      python3 "$PMSET_VALIDATOR" --since-epoch "$SOAK_STARTED_EPOCH" "$PMSET_LOG_PATH"; then
      FAILURES=$((FAILURES + 1))
    fi
  fi
elif [[ "$REQUIRE_SLEEP_WAKE" -eq 1 ]]; then
  if ! run_step "require-sleep-wake-after-start" \
    /bin/bash -lc 'echo "--require-sleep-wake requires local macOS pmset"; exit 1'; then
    FAILURES=$((FAILURES + 1))
  fi
fi

if [[ "$FAILURES" -eq 0 ]]; then
  write_report "passed"
  write_evidence_json "passed"
  echo "ok remote SSH soak report: $REPORT"
else
  write_report "failed"
  write_evidence_json "failed"
  echo "remote SSH soak completed with $FAILURES failure(s): $REPORT" >&2
  exit 1
fi
