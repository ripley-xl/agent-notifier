#!/usr/bin/env python3
import base64
import json
import hashlib
import hmac
import os
import secrets
import socket
import stat
import subprocess
import sys
import time

VERSION = "0.1.5"
REMOTE_HOST_ID = os.environ.get("CODEISLAND_REMOTE_HOST_ID", "")
REMOTE_HOST_NAME = os.environ.get("CODEISLAND_REMOTE_HOST_NAME", "")
SOURCE = os.environ.get("CODEISLAND_SOURCE", "")
try:
    TIMEOUT_SECONDS = max(1, min(int(os.environ.get("CODEISLAND_TIMEOUT_SECONDS", "300")), 300))
except Exception:
    TIMEOUT_SECONDS = 300
REMOTE_PROTOCOL = "agent-notifier.remote.v2"
REMOTE_KEY_ID = "default"
REMOTE_SKEW_SECONDS = 300
MAX_RESPONSE_BYTES = 2 * 1024 * 1024


def _safe_runtime_id(value):
    cleaned = []
    for ch in value:
        cleaned.append(ch if ch.isalnum() or ch in "-_." else "-")
    collapsed = "-".join(part for part in "".join(cleaned).split("-") if part)
    trimmed = collapsed.strip("-_.")[:48].strip("-_.")
    return trimmed or "host"


def _default_socket_path():
    runtime_id = _safe_runtime_id(REMOTE_HOST_ID)
    return f"/tmp/agent-notifier-{os.getuid()}-{runtime_id}/events.sock"


def _load_remote_secret():
    if not REMOTE_HOST_ID:
        return ""
    runtime_id = _safe_runtime_id(REMOTE_HOST_ID)
    path = os.path.join(os.path.expanduser("~"), ".agent-notifier", "hosts", runtime_id, "auth.json")
    try:
        st = os.stat(path)
        if st.st_uid != os.getuid():
            return ""
        if stat.S_IMODE(st.st_mode) & 0o077:
            return ""
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
        if data.get("host_id") != REMOTE_HOST_ID:
            return ""
        secret = data.get("secret")
        return secret if isinstance(secret, str) else ""
    except Exception:
        return ""


# Agent Notifier injects CODEISLAND_SOCKET_PATH via the hook command. The
# fallback remains per-user and per-host, never a shared /tmp socket.
SOCKET_PATH = os.environ.get("CODEISLAND_SOCKET_PATH") or _default_socket_path()
TCP_ENDPOINT = os.environ.get("CODEISLAND_TCP_ENDPOINT", "")
REMOTE_SECRET = _load_remote_secret()


def _default_spool_dir():
    runtime_id = _safe_runtime_id(REMOTE_HOST_ID)
    return os.path.join(os.path.expanduser("~"), ".agent-notifier", "spool", runtime_id)


SPOOL_DIR = os.environ.get("CODEISLAND_SPOOL_DIR") or _default_spool_dir()


def _normalize_event(name):
    """Best-effort normalization matching AgentNotifierCore.EventNormalizer."""
    if not isinstance(name, str):
        return ""
    # Cursor (camelCase)
    if name == "beforeSubmitPrompt":
        return "UserPromptSubmit"
    if name == "beforeShellExecution":
        return "PreToolUse"
    if name == "afterShellExecution":
        return "PostToolUse"
    if name == "beforeReadFile":
        return "PreToolUse"
    if name == "afterFileEdit":
        return "PostToolUse"
    if name == "beforeMCPExecution":
        return "PreToolUse"
    if name == "afterMCPExecution":
        return "PostToolUse"
    if name == "afterAgentThought":
        return "Notification"
    if name == "afterAgentResponse":
        return "AfterAgentResponse"
    if name == "stop":
        return "Stop"
    # Gemini
    if name == "BeforeTool":
        return "PreToolUse"
    if name == "AfterTool":
        return "PostToolUse"
    if name == "BeforeAgent":
        return "SubagentStart"
    if name == "AfterAgent":
        return "SubagentStop"
    # GitHub Copilot CLI
    if name == "sessionStart":
        return "SessionStart"
    if name == "sessionEnd":
        return "SessionEnd"
    if name == "userPromptSubmitted":
        return "UserPromptSubmit"
    if name == "preToolUse":
        return "PreToolUse"
    if name == "postToolUse":
        return "PostToolUse"
    if name == "errorOccurred":
        return "Notification"
    # TraeCli (snake_case)
    if name == "session_start":
        return "SessionStart"
    if name == "session_end":
        return "SessionEnd"
    if name == "user_prompt_submit":
        return "UserPromptSubmit"
    if name == "pre_tool_use":
        return "PreToolUse"
    if name == "post_tool_use":
        return "PostToolUse"
    if name == "post_tool_use_failure":
        return "PostToolUseFailure"
    if name == "permission_request":
        return "PermissionRequest"
    if name == "subagent_start":
        return "SubagentStart"
    if name == "subagent_stop":
        return "SubagentStop"
    if name == "pre_compact":
        return "PreCompact"
    if name == "post_compact":
        return "PostCompact"
    if name == "notification":
        return "Notification"
    # Hermes (Nous Research) — snake_case, diverged from Claude/Gemini (#226).
    # `subagent_stop` is already handled above.
    if name == "pre_tool_call":
        return "PreToolUse"
    if name == "post_tool_call":
        return "PostToolUse"
    if name == "pre_llm_call":
        return "UserPromptSubmit"
    if name == "on_session_start":
        return "SessionStart"
    if name == "on_session_end":
        return "SessionEnd"
    if name == "on_session_reset":
        return "SessionEnd"
    return name


def _claude_jsonl_path(session_id, cwd):
    if not session_id or not cwd:
        return None
    home = os.path.expanduser("~")
    project_dir = cwd.replace("/", "-").replace(".", "-")
    path = os.path.join(home, ".claude", "projects", project_dir, f"{session_id}.jsonl")
    return path if os.path.exists(path) else None


def _codebuddy_jsonl_path(session_id, cwd):
    if not session_id or not cwd:
        return None
    home = os.path.expanduser("~")
    project_dir = cwd.replace("/", "-").replace(".", "-")
    path = os.path.join(home, ".codebuddy", "projects", project_dir, f"{session_id}.jsonl")
    return path if os.path.exists(path) else None


def _scan_session_jsonl(path):
    if not path:
        return {}

    summary = None
    first_user = None
    last_user = None
    last_assistant = None

    try:
        with open(path, "r", encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    payload = json.loads(line)
                except Exception:
                    continue

                msg_type = payload.get("type")
                role = payload.get("role")
                content = payload.get("content")
                if not isinstance(content, str) or not content.strip():
                    continue

                if msg_type == "summary" and not summary:
                    summary = content
                if role == "user":
                    if not first_user:
                        first_user = content
                    last_user = content
                elif role == "assistant":
                    last_assistant = content
    except Exception:
        return {}

    return {
        "session_title": summary or first_user,
        "last_user_message": last_user,
        "last_assistant_message": last_assistant,
    }


def _scan_claude_jsonl(session_id, cwd):
    return _scan_session_jsonl(_claude_jsonl_path(session_id, cwd))


def _scan_codebuddy_jsonl(session_id, cwd):
    return _scan_session_jsonl(_codebuddy_jsonl_path(session_id, cwd))


def _read_stdin_json():
    try:
        return json.load(sys.stdin)
    except Exception:
        return None


def _canonical_json(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")


def _sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def _envelope_signature(direction, host_id, key_id, timestamp_ms, nonce, payload_sha256, request_nonce=""):
    message = "\n".join([
        REMOTE_PROTOCOL,
        direction,
        host_id,
        key_id,
        timestamp_ms,
        nonce,
        payload_sha256,
        request_nonce or "",
    ]).encode("utf-8")
    return hmac.new(REMOTE_SECRET.encode("utf-8"), message, hashlib.sha256).hexdigest()


def _wrap_remote_envelope(payload):
    if not REMOTE_HOST_ID or not REMOTE_SECRET:
        return None
    payload_bytes = _canonical_json(payload)
    timestamp_ms = str(int(time.time() * 1000))
    nonce = secrets.token_hex(16)
    payload_hash = _sha256_hex(payload_bytes)
    auth = {
        "host_id": REMOTE_HOST_ID,
        "key_id": REMOTE_KEY_ID,
        "direction": "request",
        "ts_ms": timestamp_ms,
        "nonce": nonce,
        "payload_sha256": payload_hash,
        "hmac_sha256": _envelope_signature("request", REMOTE_HOST_ID, REMOTE_KEY_ID, timestamp_ms, nonce, payload_hash),
    }
    return {
        "wire": {
            "protocol": REMOTE_PROTOCOL,
            "payload_b64": base64.b64encode(payload_bytes).decode("ascii"),
            "auth": auth,
        },
        "auth": auth,
    }


def _unwrap_remote_response(response_text, request_auth):
    try:
        envelope = json.loads(response_text)
    except Exception:
        return None if request_auth else response_text
    if envelope.get("protocol") != REMOTE_PROTOCOL:
        return None if request_auth else response_text
    try:
        auth = envelope["auth"]
        payload_b64 = envelope["payload_b64"]
        payload = base64.b64decode(payload_b64)
        direction = auth["direction"]
        host_id = auth["host_id"]
        key_id = auth["key_id"]
        timestamp_ms = str(auth["ts_ms"])
        nonce = auth["nonce"]
        request_nonce = auth["request_nonce"]
        payload_hash = auth["payload_sha256"]
        signature = auth["hmac_sha256"]
    except Exception:
        return None
    if direction != "response" or host_id != REMOTE_HOST_ID or key_id != request_auth.get("key_id"):
        return None
    if request_nonce != request_auth.get("nonce"):
        return None
    try:
        if abs((time.time() * 1000) - int(timestamp_ms)) > REMOTE_SKEW_SECONDS * 1000:
            return None
    except Exception:
        return None
    if not hmac.compare_digest(payload_hash, _sha256_hex(payload)):
        return None
    expected = _envelope_signature("response", host_id, key_id, timestamp_ms, nonce, payload_hash, request_nonce)
    if not hmac.compare_digest(signature, expected):
        return None
    return payload.decode("utf-8")


def _recv_response(sock):
    chunks = []
    total = 0
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        total += len(chunk)
        if total > MAX_RESPONSE_BYTES:
            return None
        chunks.append(chunk)
    if not chunks:
        return None
    return b"".join(chunks)


def _send_event(payload, expects_response):
    wrapped = _wrap_remote_envelope(payload)
    if REMOTE_HOST_ID and not wrapped:
        return None
    wire_payload = wrapped["wire"] if wrapped else payload
    request_auth = wrapped["auth"] if wrapped else None
    if TCP_ENDPOINT:
        try:
            tcp_host, tcp_port = TCP_ENDPOINT.rsplit(":", 1)
            tcp_port = int(tcp_port)
        except Exception:
            return None
        if tcp_host != "127.0.0.1" or tcp_port <= 0 or tcp_port > 65535:
            return None
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        connect_target = (tcp_host, tcp_port)
    else:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connect_target = SOCKET_PATH
    sock.settimeout(TIMEOUT_SECONDS)
    try:
        sock.connect(connect_target)
        sock.sendall(_canonical_json(wire_payload))
        sock.shutdown(socket.SHUT_WR)
        if expects_response:
            response = _recv_response(sock)
            if not response:
                return None
            try:
                text = response.decode("utf-8")
            except Exception:
                return None
            return _unwrap_remote_response(text, request_auth) if request_auth else text
        return True
    except (OSError, socket.error):
        # Socket may not exist or server may have shut down — fail silently (#45)
        return None
    finally:
        try:
            sock.close()
        except Exception:
            pass


def _safe_spool_record_id(value):
    if not isinstance(value, str):
        return False
    if len(value) > 80:
        return False
    return all(ch.isdigit() or ch in "-abcdef" for ch in value)


def _write_spool_record(payload, normalized_event):
    if not REMOTE_HOST_ID or not REMOTE_SECRET:
        return False
    wrapped = _wrap_remote_envelope(payload)
    if not wrapped:
        return False

    try:
        os.makedirs(SPOOL_DIR, mode=0o700, exist_ok=True)
        os.chmod(SPOOL_DIR, 0o700)
        st = os.stat(SPOOL_DIR)
        if st.st_uid != os.getuid():
            return False
        if stat.S_IMODE(st.st_mode) & 0o077:
            return False

        created_at_ms = str(int(time.time() * 1000))
        record_id = f"{created_at_ms}-{wrapped['auth']['nonce']}"
        if not _safe_spool_record_id(record_id):
            return False
        record = {
            "version": 1,
            "id": record_id,
            "created_at_ms": created_at_ms,
            "host_id": REMOTE_HOST_ID,
            "source": SOURCE,
            "event": normalized_event,
            "wire": wrapped["wire"],
        }

        final_path = os.path.join(SPOOL_DIR, f"{record_id}.json")
        tmp_path = os.path.join(SPOOL_DIR, f".{record_id}.{os.getpid()}.tmp")
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(_canonical_json(record))
                handle.write(b"\n")
        except Exception:
            try:
                os.close(fd)
            except Exception:
                pass
            raise
        os.replace(tmp_path, final_path)
        os.chmod(final_path, 0o600)
        return True
    except Exception:
        try:
            if "tmp_path" in locals() and os.path.exists(tmp_path):
                os.unlink(tmp_path)
        except Exception:
            pass
        return False


def _health_signature(host_id, nonce, timestamp):
    message = f"agent-notifier-health:v1:{host_id}:{nonce}:{timestamp}".encode("utf-8")
    return hmac.new(REMOTE_SECRET.encode("utf-8"), message, hashlib.sha256).hexdigest()


def _run_health_probe():
    if not REMOTE_HOST_ID or not REMOTE_SECRET:
        return 1
    nonce = secrets.token_hex(16)
    timestamp = str(int(time.time()))
    payload = {
        "hook_event_name": "AgentNotifierHealth",
        "_agent_notifier_health": True,
        "_source": "agent-notifier",
        "_remote_host_id": REMOTE_HOST_ID,
        "_remote_host_name": REMOTE_HOST_NAME,
        "_remote_nonce": nonce,
        "_remote_timestamp": timestamp,
        "_remote_signature": _health_signature(REMOTE_HOST_ID, nonce, timestamp),
    }
    response = _send_event(payload, True)
    if response:
        print(response)
        return 0
    return 1


def _blocking_fallback_response(payload, normalized_event):
    if normalized_event == "PermissionRequest":
        return {
            "hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": {
                    "behavior": "deny",
                },
            },
        }
    if normalized_event == "Notification" and payload.get("question"):
        return {
            "hookSpecificOutput": {
                "hookEventName": "Notification",
            },
        }
    return None


def _get_tty():
    pid = os.getppid()
    for _ in range(20):
        if pid <= 1:
            break
        try:
            result = subprocess.run(
                ["ps", "-p", str(pid), "-o", "tty=,ppid="],
                capture_output=True,
                text=True,
                timeout=2,
            )
            parts = result.stdout.strip().split()
            if not parts:
                break
            tty = parts[0]
            if tty and tty not in {"??", "-"}:
                return tty if tty.startswith("/dev/") else f"/dev/{tty}"
            if len(parts) >= 2:
                pid = int(parts[1])
            else:
                break
        except Exception:
            break
    return None


def main():
    if "--version" in sys.argv:
        print(VERSION)
        return 0
    if "--health" in sys.argv:
        return _run_health_probe()

    data = _read_stdin_json()
    if not data:
        return 1

    event_name = data.get("hook_event_name") or data.get("event")
    session_id = data.get("session_id")
    cwd = data.get("cwd") or os.getcwd()
    if not event_name or not session_id:
        return 1

    normalized_event = _normalize_event(event_name)

    payload = dict(data)
    payload["hook_event_name"] = event_name
    payload["session_id"] = session_id
    payload["cwd"] = cwd
    payload["_source"] = payload.get("_source") or SOURCE
    payload["_remote_host_id"] = payload.get("_remote_host_id") or REMOTE_HOST_ID
    payload["_remote_host_name"] = payload.get("_remote_host_name") or REMOTE_HOST_NAME
    payload["_tty"] = payload.get("_tty") or _get_tty()

    if SOURCE == "claude":
        extras = _scan_claude_jsonl(session_id, cwd)
        for key, value in extras.items():
            if value and not payload.get(key):
                payload[key] = value
        if normalized_event == "UserPromptSubmit" and not payload.get("prompt"):
            prompt = extras.get("last_user_message")
            if prompt:
                payload["prompt"] = prompt

    if SOURCE == "codebuddy":
        extras = _scan_codebuddy_jsonl(session_id, cwd)
        for key, value in extras.items():
            if value and not payload.get(key):
                payload[key] = value
        if normalized_event == "UserPromptSubmit" and not payload.get("prompt"):
            prompt = extras.get("last_user_message")
            if prompt:
                payload["prompt"] = prompt

    # Blocking events: permission prompts + question prompts
    expects_response = normalized_event == "PermissionRequest" or (
        normalized_event == "Notification" and payload.get("question")
    )
    response = _send_event(payload, expects_response)
    if expects_response:
        if response:
            print(response)
        else:
            fallback = _blocking_fallback_response(payload, normalized_event)
            if fallback:
                print(json.dumps(fallback, separators=(",", ":"), sort_keys=True))
    elif response is None:
        _write_spool_record(payload, normalized_event)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
