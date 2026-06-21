#!/usr/bin/env python3
"""Validate Agent Notifier remote SSH transport against a real SSH host.

The script is intentionally self-contained and non-destructive: it uploads the
current remote hook into a remote /tmp directory, points HOME at a temporary
remote home, and removes the whole directory on exit.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import pathlib
import secrets
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from typing import Any


PROTOCOL = "agent-notifier.remote.v2"


def canonical_json(value: Any) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def safe_runtime_id(value: str) -> str:
    cleaned = "".join(ch if ch.isalnum() or ch in "-_." else "-" for ch in value)
    collapsed = "-".join(part for part in cleaned.split("-") if part)
    trimmed = collapsed.strip("-_.")[:48].strip("-_.")
    return trimmed or "host"


def envelope_signature(
    *,
    secret: str,
    direction: str,
    host_id: str,
    key_id: str,
    timestamp_ms: str,
    nonce: str,
    payload_sha256: str,
    request_nonce: str = "",
) -> str:
    message = "\n".join(
        [
            PROTOCOL,
            direction,
            host_id,
            key_id,
            timestamp_ms,
            nonce,
            payload_sha256,
            request_nonce,
        ]
    ).encode("utf-8")
    return hmac.new(secret.encode("utf-8"), message, hashlib.sha256).hexdigest()


def make_response_envelope(payload: bytes, request_auth: dict[str, Any], secret: str) -> bytes:
    timestamp_ms = str(int(time.time() * 1000))
    nonce = secrets.token_hex(16)
    host_id = str(request_auth["host_id"])
    key_id = str(request_auth["key_id"])
    request_nonce = str(request_auth["nonce"])
    payload_hash = sha256_hex(payload)
    auth = {
        "host_id": host_id,
        "key_id": key_id,
        "direction": "response",
        "ts_ms": timestamp_ms,
        "nonce": nonce,
        "request_nonce": request_nonce,
        "payload_sha256": payload_hash,
        "hmac_sha256": envelope_signature(
            secret=secret,
            direction="response",
            host_id=host_id,
            key_id=key_id,
            timestamp_ms=timestamp_ms,
            nonce=nonce,
            payload_sha256=payload_hash,
            request_nonce=request_nonce,
        ),
    }
    envelope = {
        "protocol": PROTOCOL,
        "payload_b64": base64.b64encode(payload).decode("ascii"),
        "auth": auth,
    }
    return canonical_json(envelope)


@dataclass
class HookCapture:
    payload: dict[str, Any]
    auth: dict[str, Any]


class SignedHookServer:
    def __init__(
        self,
        *,
        secret: str,
        host_id: str,
        mode: str,
        unix_path: str | None = None,
        response_payload: bytes | None = None,
    ) -> None:
        self.secret = secret
        self.host_id = host_id
        self.mode = mode
        self.unix_path = unix_path
        self.response_payload = response_payload
        self.port: int | None = None
        self.capture: HookCapture | None = None
        self.error: str | None = None
        self._ready = threading.Event()
        self._done = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()
        if not self._ready.wait(timeout=5):
            raise RuntimeError("local validation server did not start")

    def wait(self, timeout: float = 10) -> HookCapture:
        if not self._done.wait(timeout=timeout):
            raise RuntimeError("local validation server timed out waiting for hook event")
        if self.error:
            raise RuntimeError(self.error)
        if not self.capture:
            raise RuntimeError("local validation server captured no event")
        return self.capture

    def _run(self) -> None:
        try:
            if self.mode == "unix":
                assert self.unix_path
                try:
                    os.unlink(self.unix_path)
                except FileNotFoundError:
                    pass
                server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                server.bind(self.unix_path)
            else:
                server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                server.bind(("127.0.0.1", 0))
                self.port = int(server.getsockname()[1])
            server.listen(1)
            self._ready.set()
            server.settimeout(15)
            conn, _ = server.accept()
            with conn:
                data = b""
                while True:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                payload, auth = self._verify_request(data)
                self.capture = HookCapture(payload=payload, auth=auth)
                response_payload = self.response_payload or canonical_json(
                    {"ok": True, "type": "agent-notifier-health", "host_id": self.host_id}
                )
                conn.sendall(make_response_envelope(response_payload, auth, self.secret))
        except Exception as exc:  # noqa: BLE001 - report validation error to caller
            self.error = str(exc)
        finally:
            try:
                server.close()
            except Exception:
                pass
            if self.mode == "unix" and self.unix_path:
                try:
                    os.unlink(self.unix_path)
                except FileNotFoundError:
                    pass
            self._done.set()

    def _verify_request(self, data: bytes) -> tuple[dict[str, Any], dict[str, Any]]:
        raw = json.loads(data.decode("utf-8"))
        if raw.get("protocol") != PROTOCOL:
            raise ValueError("request is not a remote v2 envelope")
        auth = raw.get("auth")
        if not isinstance(auth, dict):
            raise ValueError("remote envelope missing auth")
        if auth.get("host_id") != self.host_id:
            raise ValueError(f"unexpected host id {auth.get('host_id')!r}")
        if auth.get("direction") != "request":
            raise ValueError("remote envelope direction is not request")

        payload = base64.b64decode(str(raw["payload_b64"]))
        payload_hash = sha256_hex(payload)
        if not hmac.compare_digest(str(auth.get("payload_sha256")), payload_hash):
            raise ValueError("payload hash mismatch")
        expected = envelope_signature(
            secret=self.secret,
            direction="request",
            host_id=self.host_id,
            key_id=str(auth["key_id"]),
            timestamp_ms=str(auth["ts_ms"]),
            nonce=str(auth["nonce"]),
            payload_sha256=payload_hash,
        )
        if not hmac.compare_digest(str(auth.get("hmac_sha256")), expected):
            raise ValueError("remote envelope signature mismatch")

        decoded = json.loads(payload.decode("utf-8"))
        if decoded.get("_agent_notifier_health") is True:
            self._verify_health_payload(decoded)
        return decoded, auth

    def _verify_health_payload(self, payload: dict[str, Any]) -> None:
        nonce = str(payload.get("_remote_nonce") or "")
        timestamp = str(payload.get("_remote_timestamp") or "")
        signature = str(payload.get("_remote_signature") or "")
        message = f"agent-notifier-health:v1:{self.host_id}:{nonce}:{timestamp}".encode("utf-8")
        expected = hmac.new(self.secret.encode("utf-8"), message, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(signature, expected):
            raise ValueError("remote health payload signature mismatch")


def run_ssh(args: argparse.Namespace, command: str, *, stdin: bytes | None = None, timeout: int = 30) -> subprocess.CompletedProcess[bytes]:
    ssh_cmd = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=8",
        *args.ssh_arg,
        args.host,
        command,
    ]
    return subprocess.run(ssh_cmd, input=stdin, capture_output=True, timeout=timeout, check=False)


def require_ok(result: subprocess.CompletedProcess[bytes], action: str) -> str:
    if result.returncode != 0:
        stderr = result.stderr.decode("utf-8", errors="replace").strip()
        stdout = result.stdout.decode("utf-8", errors="replace").strip()
        detail = stderr or stdout or f"exit {result.returncode}"
        raise RuntimeError(f"{action} failed: {detail}")
    return result.stdout.decode("utf-8", errors="replace")


def remote_env(**values: str) -> str:
    return " ".join(f"{key}={shlex.quote(value)}" for key, value in values.items() if value)


def start_ssh_forward(args: argparse.Namespace, remote_spec: str, local_spec: str) -> subprocess.Popen[bytes]:
    cmd = [
        "ssh",
        "-N",
        "-T",
        "-o",
        "BatchMode=yes",
        "-o",
        "ExitOnForwardFailure=yes",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=2",
        "-o",
        "StreamLocalBindUnlink=yes",
        "-o",
        "StreamLocalBindMask=0177",
        "-o",
        "ControlMaster=no",
        "-o",
        "ControlPath=none",
        *args.ssh_arg,
        "-R",
        f"{remote_spec}:{local_spec}",
        args.host,
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    time.sleep(0.8)
    if proc.poll() is not None:
        stderr = (proc.stderr.read() if proc.stderr else b"").decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"ssh forward failed: {stderr or proc.returncode}")
    return proc


def stop_process(proc: subprocess.Popen[bytes]) -> None:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=3)


def setup_remote(args: argparse.Namespace, hook_source: str, host_id: str, secret: str) -> tuple[str, str, str]:
    tmp = require_ok(
        run_ssh(args, "mktemp -d /tmp/agent-notifier-validate.XXXXXX", timeout=15),
        "create remote temp dir",
    ).strip()
    runtime_id = safe_runtime_id(host_id)
    script = f"""
import base64, json, os, pathlib
tmp = pathlib.Path({tmp!r})
home = tmp / "home"
hook = tmp / "agent-notifier-remote-hook.py"
runtime_id = {runtime_id!r}
host_id = {host_id!r}
secret = {secret!r}
hook.write_bytes(base64.b64decode({base64.b64encode(hook_source.encode()).decode('ascii')!r}))
os.chmod(hook, 0o755)
auth_dir = home / ".agent-notifier" / "hosts" / runtime_id
auth_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
os.chmod(auth_dir, 0o700)
auth_path = auth_dir / "auth.json"
auth_path.write_text(json.dumps({{"version": 1, "host_id": host_id, "secret": secret}}, sort_keys=True) + "\\n")
os.chmod(auth_path, 0o600)
print(str(tmp))
print(str(home))
print(str(hook))
"""
    out = require_ok(run_ssh(args, "python3 -", stdin=script.encode("utf-8"), timeout=20), "upload remote hook")
    remote_tmp, remote_home, remote_hook = out.strip().splitlines()[-3:]
    return remote_tmp, remote_home, remote_hook


def run_remote_health(
    args: argparse.Namespace,
    *,
    remote_home: str,
    remote_hook: str,
    host_id: str,
    host_name: str,
    socket_path: str | None = None,
    tcp_endpoint: str | None = None,
) -> dict[str, Any]:
    env = remote_env(
        HOME=remote_home,
        CODEISLAND_REMOTE_HOST_ID=host_id,
        CODEISLAND_REMOTE_HOST_NAME=host_name,
        CODEISLAND_SOURCE="agent-notifier",
        CODEISLAND_SOCKET_PATH=socket_path or "",
        CODEISLAND_TCP_ENDPOINT=tcp_endpoint or "",
    )
    command = f"{env} python3 {shlex.quote(remote_hook)} --health"
    result = run_ssh(args, command, timeout=20)
    out = require_ok(result, "run remote health probe")
    line = [item for item in out.splitlines() if item.strip()][-1]
    data = json.loads(line)
    if data.get("ok") is not True or data.get("host_id") != host_id:
        raise RuntimeError(f"unexpected health response: {line}")
    return data


def is_forward_failure(error: Exception) -> bool:
    message = str(error).lower()
    return any(
        token in message
        for token in (
            "ssh forward failed",
            "remote port forwarding failed",
            "administratively prohibited",
            "allowtcpforwarding",
            "forwarding disabled",
            "streamlocal forwarding",
            "cannot listen",
            "open failed",
        )
    )


def expect_forwarding_unavailable(label: str, validation: Any) -> None:
    try:
        validation()
    except Exception as exc:  # noqa: BLE001 - distinguish expected sshd policy failures
        if is_forward_failure(exc):
            print(f"ok {label} unavailable as expected")
            return
        raise RuntimeError(f"{label} failed for a non-forwarding reason: {exc}") from exc
    raise RuntimeError(f"{label} unexpectedly succeeded")


def validate_unix(
    args: argparse.Namespace,
    remote_tmp: str,
    remote_home: str,
    remote_hook: str,
    host_id: str,
    secret: str,
    *,
    announce: bool = True,
) -> None:
    local_socket = os.path.join(tempfile.gettempdir(), f"agent-notifier-validate-{secrets.token_hex(8)}.sock")
    remote_socket = f"{remote_tmp}/events.sock"
    server = SignedHookServer(secret=secret, host_id=host_id, mode="unix", unix_path=local_socket)
    server.start()
    proc: subprocess.Popen[bytes] | None = None
    try:
        proc = start_ssh_forward(args, remote_socket, local_socket)
        run_remote_health(
            args,
            remote_home=remote_home,
            remote_hook=remote_hook,
            host_id=host_id,
            host_name="validation",
            socket_path=remote_socket,
        )
        capture = server.wait()
        if capture.payload.get("_agent_notifier_health") is not True:
            raise RuntimeError("unix validation did not capture health probe")
        if announce:
            print("ok unix reverse socket")
    finally:
        if proc:
            stop_process(proc)


def validate_tcp(
    args: argparse.Namespace,
    remote_home: str,
    remote_hook: str,
    host_id: str,
    secret: str,
    *,
    announce: bool = True,
) -> None:
    local_server = SignedHookServer(secret=secret, host_id=host_id, mode="tcp")
    local_server.start()
    assert local_server.port is not None
    proc: subprocess.Popen[bytes] | None = None
    remote_port = 41000 + (int(secrets.token_hex(2), 16) % 19000)
    try:
        proc = start_ssh_forward(args, f"127.0.0.1:{remote_port}", f"127.0.0.1:{local_server.port}")
        run_remote_health(
            args,
            remote_home=remote_home,
            remote_hook=remote_hook,
            host_id=host_id,
            host_name="validation",
            tcp_endpoint=f"127.0.0.1:{remote_port}",
        )
        capture = local_server.wait()
        if capture.payload.get("_agent_notifier_health") is not True:
            raise RuntimeError("tcp validation did not capture health probe")
        if announce:
            print("ok tcp fallback")
    finally:
        if proc:
            stop_process(proc)


def validate_spool(args: argparse.Namespace, remote_tmp: str, remote_home: str, remote_hook: str, host_id: str, secret: str) -> None:
    spool_dir = f"{remote_tmp}/spool"
    event = {"hook_event_name": "SessionStart", "session_id": "validate-session", "cwd": "/tmp/agent-notifier"}
    env = remote_env(
        HOME=remote_home,
        CODEISLAND_REMOTE_HOST_ID=host_id,
        CODEISLAND_REMOTE_HOST_NAME="validation",
        CODEISLAND_SOURCE="agent-notifier",
        CODEISLAND_SOCKET_PATH=f"{remote_tmp}/missing.sock",
        CODEISLAND_SPOOL_DIR=spool_dir,
    )
    command = f"{env} python3 {shlex.quote(remote_hook)}"
    require_ok(run_ssh(args, command, stdin=canonical_json(event), timeout=20), "write remote spool record")
    fetch = f"""
import json, pathlib
spool = pathlib.Path({spool_dir!r})
files = sorted(spool.glob("*.json"))
if not files:
    raise SystemExit("no spool records")
print(files[0].read_text())
"""
    raw = require_ok(run_ssh(args, "python3 -", stdin=fetch.encode("utf-8"), timeout=15), "fetch remote spool record")
    record = json.loads(raw)
    wire = canonical_json(record["wire"])
    server = SignedHookServer(secret=secret, host_id=host_id, mode="tcp")
    payload, auth = server._verify_request(wire)  # reuse verifier without listening
    if payload.get("hook_event_name") != "SessionStart" or auth.get("host_id") != host_id:
        raise RuntimeError("spool record did not contain expected signed event")
    print("ok signed spool record")


def validate_blocking_response(
    args: argparse.Namespace,
    remote_tmp: str,
    remote_home: str,
    remote_hook: str,
    host_id: str,
    secret: str,
    *,
    transports: tuple[str, ...] = ("unix", "tcp"),
) -> None:
    response_payloads = {
        "permission": {
            "hookSpecificOutput": {
                "hookEventName": "PermissionRequest",
                "decision": {"behavior": "deny", "message": "validator-denied"},
            }
        },
        "question": {"answer": "validator-answer"},
    }
    events = {
        "permission": {
            "hook_event_name": "PermissionRequest",
            "session_id": "validate-permission",
            "cwd": "/tmp/agent-notifier",
            "tool_name": "Bash",
            "tool_input": {"command": "echo validate"},
        },
        "question": {
            "hook_event_name": "Notification",
            "session_id": "validate-question",
            "cwd": "/tmp/agent-notifier",
            "question": "Continue validation?",
        },
    }

    def run_blocking_event(label: str, event: dict[str, Any], transport: str) -> None:
        response_payload = canonical_json(response_payloads[label])
        remote_socket = ""
        tcp_endpoint = ""

        if transport == "unix":
            local_socket = os.path.join(tempfile.gettempdir(), f"agent-notifier-blocking-{secrets.token_hex(8)}.sock")
            remote_socket = f"{remote_tmp}/blocking-{label}.sock"
            server = SignedHookServer(
                secret=secret,
                host_id=host_id,
                mode="unix",
                unix_path=local_socket,
                response_payload=response_payload,
            )
            forward_remote = remote_socket
            forward_local = local_socket
        elif transport == "tcp":
            server = SignedHookServer(
                secret=secret,
                host_id=host_id,
                mode="tcp",
                response_payload=response_payload,
            )
            forward_local = ""
            remote_port = 41000 + (int(secrets.token_hex(2), 16) % 19000)
            forward_remote = f"127.0.0.1:{remote_port}"
            tcp_endpoint = f"127.0.0.1:{remote_port}"
        else:
            raise ValueError(f"unsupported blocking transport {transport!r}")

        server.start()
        if transport == "tcp":
            assert server.port is not None
            forward_local = f"127.0.0.1:{server.port}"

        proc: subprocess.Popen[bytes] | None = None
        try:
            proc = start_ssh_forward(args, forward_remote, forward_local)
            env = remote_env(
                HOME=remote_home,
                CODEISLAND_REMOTE_HOST_ID=host_id,
                CODEISLAND_REMOTE_HOST_NAME="validation",
                CODEISLAND_SOURCE="agent-notifier",
                CODEISLAND_SOCKET_PATH=remote_socket,
                CODEISLAND_TCP_ENDPOINT=tcp_endpoint,
            )
            command = f"{env} python3 {shlex.quote(remote_hook)}"
            stdout = require_ok(
                run_ssh(args, command, stdin=canonical_json(event), timeout=20),
                f"run blocking {label} event over {transport}",
            )
            capture = server.wait()
            if capture.payload.get("hook_event_name") != event["hook_event_name"]:
                raise RuntimeError(f"blocking {label} over {transport} captured wrong event: {capture.payload!r}")
            lines = [line for line in stdout.splitlines() if line.strip()]
            if not lines:
                raise RuntimeError(f"blocking {label} over {transport} returned no response")
            decoded = json.loads(lines[-1])
            if decoded != response_payloads[label]:
                raise RuntimeError(f"blocking {label} over {transport} response mismatch: {decoded!r}")
        finally:
            if proc:
                stop_process(proc)

    for transport in transports:
        for label, event in events.items():
            run_blocking_event(label, event, transport)

    print(f"ok blocking permission/question responses over {'/'.join(transports)}")


def validate_tmux_control(args: argparse.Namespace, remote_tmp: str, remote_control_script: str) -> bool:
    tmux_check = run_ssh(args, "command -v tmux >/dev/null 2>&1", timeout=15)
    if tmux_check.returncode != 0:
        print("skip tmux prompt injection (tmux not found)")
        return False

    session_name = "agent-notifier-validate-" + secrets.token_hex(8)
    capture_path = f"{remote_tmp}/tmux-control-capture.txt"
    prompt = "agent-notifier-remote-control-" + secrets.token_hex(8)

    setup = f"""
import json, pathlib, shlex, subprocess

session = {session_name!r}
capture = {capture_path!r}

def run(args, check=True):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if check and result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {{result.returncode}}"
        raise SystemExit(detail)
    return result

pathlib.Path(capture).parent.mkdir(parents=True, exist_ok=True)
subprocess.run(["tmux", "kill-session", "-t", session], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
shell_command = "IFS= read -r line; printf '%s' \\"$line\\" > " + shlex.quote(capture) + "; sleep 30"
run(["tmux", "new-session", "-d", "-s", session, "sh -lc " + shlex.quote(shell_command)])
pane = run(["tmux", "display-message", "-p", "-t", session + ":0.0", "#{{pane_id}}"]).stdout.strip()
if not pane:
    raise SystemExit("tmux pane id missing")
print(json.dumps({{"session": session, "pane": pane, "capture": capture}}, sort_keys=True))
"""
    info_raw = require_ok(
        run_ssh(args, "python3 -", stdin=setup.encode("utf-8"), timeout=20),
        "create remote tmux control session",
    )
    try:
        info = json.loads([line for line in info_raw.splitlines() if line.strip()][-1])
        pane = str(info["pane"])
        request = {
            "mode": "tmux",
            "prompt": prompt,
            "source": "claude",
            "tmux_pane": pane,
        }
        out = require_ok(
            run_ssh(
                args,
                f"python3 -c {shlex.quote(remote_control_script)}",
                stdin=canonical_json(request),
                timeout=20,
            ),
            "send tmux prompt",
        )
        if "Prompt sent via tmux" not in out:
            raise RuntimeError(f"unexpected tmux control output: {out.strip()!r}")

        fetch = f"""
import pathlib, time
capture = pathlib.Path({capture_path!r})
for _ in range(50):
    if capture.exists():
        text = capture.read_text()
        if text:
            print(text)
            raise SystemExit(0)
    time.sleep(0.1)
raise SystemExit("tmux capture did not receive prompt")
"""
        captured = require_ok(
            run_ssh(args, "python3 -", stdin=fetch.encode("utf-8"), timeout=15),
            "read tmux prompt capture",
        )
        if captured.rstrip("\n") != prompt:
            raise RuntimeError(f"tmux prompt mismatch: {captured.rstrip()!r}")
        print("ok tmux prompt injection")
        return True
    finally:
        cleanup = f"tmux kill-session -t {shlex.quote(session_name)} >/dev/null 2>&1 || true"
        run_ssh(args, cleanup, timeout=10)


def validate_zellij_control(args: argparse.Namespace, remote_tmp: str, remote_control_script: str) -> bool:
    zellij_check = run_ssh(args, "command -v zellij >/dev/null 2>&1", timeout=15)
    if zellij_check.returncode != 0:
        print("skip zellij prompt injection (zellij not found)")
        return False

    session_name = "agent-notifier-validate-" + secrets.token_hex(8)
    capture_path = f"{remote_tmp}/zellij-control-capture.txt"
    prompt = "agent-notifier-zellij-control-" + secrets.token_hex(8)

    setup = f"""
import json, pathlib, shlex, subprocess

session = {session_name!r}
capture = {capture_path!r}

def run(args, check=True):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if check and result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit {{result.returncode}}"
        raise SystemExit(detail)
    return result

pathlib.Path(capture).parent.mkdir(parents=True, exist_ok=True)
subprocess.run(["zellij", "kill-session", session], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
run(["zellij", "attach", "--create-background", session])
shell_command = "IFS= read -r line; printf '%s' \\"$line\\" > " + shlex.quote(capture) + "; sleep 30"
pane = run(["zellij", "--session", session, "run", "--", "sh", "-lc", shell_command]).stdout.strip().splitlines()[-1]
if not pane:
    raise SystemExit("zellij pane id missing")
print(json.dumps({{"session": session, "pane": pane, "capture": capture}}, sort_keys=True))
"""
    info_raw = require_ok(
        run_ssh(args, "python3 -", stdin=setup.encode("utf-8"), timeout=20),
        "create remote zellij control session",
    )
    try:
        info = json.loads([line for line in info_raw.splitlines() if line.strip()][-1])
        pane = str(info["pane"])
        request = {
            "mode": "zellij",
            "prompt": prompt,
            "source": "codex",
            "zellij_pane_id": pane,
            "zellij_session_name": session_name,
        }
        out = require_ok(
            run_ssh(
                args,
                f"python3 -c {shlex.quote(remote_control_script)}",
                stdin=canonical_json(request),
                timeout=20,
            ),
            "send zellij prompt",
        )
        if "Prompt sent via zellij" not in out:
            raise RuntimeError(f"unexpected zellij control output: {out.strip()!r}")

        fetch = f"""
import pathlib, time
capture = pathlib.Path({capture_path!r})
for _ in range(50):
    if capture.exists():
        text = capture.read_text()
        if text:
            print(text)
            raise SystemExit(0)
    time.sleep(0.1)
raise SystemExit("zellij capture did not receive prompt")
"""
        captured = require_ok(
            run_ssh(args, "python3 -", stdin=fetch.encode("utf-8"), timeout=15),
            "read zellij prompt capture",
        )
        if captured.rstrip("\n") != prompt:
            raise RuntimeError(f"zellij prompt mismatch: {captured.rstrip()!r}")
        print("ok zellij prompt injection")
        return True
    finally:
        cleanup = f"zellij kill-session {shlex.quote(session_name)} >/dev/null 2>&1 || true"
        run_ssh(args, cleanup, timeout=10)


def cleanup_remote(args: argparse.Namespace, remote_tmp: str) -> None:
    run_ssh(args, f"rm -rf {shlex.quote(remote_tmp)}", timeout=15)


def validate_host(args: argparse.Namespace, hook_source: str, remote_control_script: str, host: str) -> bool:
    args.host = host
    host_id = "validate-" + secrets.token_hex(8)
    secret = secrets.token_hex(32)
    remote_tmp = ""
    try:
        remote_tmp, remote_home, remote_hook = setup_remote(args, hook_source, host_id, secret)
        if args.mode in ("all", "unix"):
            if args.expect_forwarding in ("full",):
                validate_unix(args, remote_tmp, remote_home, remote_hook, host_id, secret)
            else:
                expect_forwarding_unavailable(
                    "unix reverse socket",
                    lambda: validate_unix(
                        args,
                        remote_tmp,
                        remote_home,
                        remote_hook,
                        host_id,
                        secret,
                        announce=False,
                    ),
                )
        if args.mode in ("all", "tcp"):
            if args.expect_forwarding in ("full", "tcp-only"):
                validate_tcp(args, remote_home, remote_hook, host_id, secret)
            else:
                expect_forwarding_unavailable(
                    "tcp fallback",
                    lambda: validate_tcp(
                        args,
                        remote_home,
                        remote_hook,
                        host_id,
                        secret,
                        announce=False,
                    ),
                )
        if args.mode in ("all", "spool"):
            validate_spool(args, remote_tmp, remote_home, remote_hook, host_id, secret)
        if args.mode in ("all", "blocking"):
            if args.expect_forwarding == "spool-only":
                if args.mode == "blocking":
                    raise RuntimeError("blocking validation requires live forwarding; spool-only supports non-blocking events only")
                print("skip blocking permission/question responses (spool-only profile has no live return path)")
            else:
                transports = ("unix", "tcp") if args.expect_forwarding == "full" else ("tcp",)
                validate_blocking_response(
                    args,
                    remote_tmp,
                    remote_home,
                    remote_hook,
                    host_id,
                    secret,
                    transports=transports,
                )
        if args.mode == "control":
            validated_control = False
            validated_control = validate_tmux_control(args, remote_tmp, remote_control_script) or validated_control
            validated_control = validate_zellij_control(args, remote_tmp, remote_control_script) or validated_control
            if not validated_control:
                raise RuntimeError("no supported remote control backend found")
        print(f"validated {host}")
        return True
    except Exception as exc:  # noqa: BLE001 - command-line validator should print concise failures
        print(f"error validating {host}: {exc}", file=sys.stderr)
        return False
    finally:
        if remote_tmp and not args.keep_remote_temp:
            cleanup_remote(args, remote_tmp)


def extract_remote_control_script(repo: pathlib.Path) -> str:
    source_path = repo / "Sources" / "CodeIsland" / "RemoteControlRunner.swift"
    source = source_path.read_text(encoding="utf-8")
    marker = 'static let remoteControlScript = #"""'
    start = source.find(marker)
    if start < 0:
        raise RuntimeError("RemoteControlRunner.remoteControlScript marker not found")
    start += len(marker)
    end = source.find('"""#', start)
    if end < 0:
        raise RuntimeError("RemoteControlRunner.remoteControlScript terminator not found")
    return source[start:end].lstrip("\n")


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate Agent Notifier remote SSH transport")
    parser.add_argument("hosts", nargs="+", help="SSH host(s) or aliases")
    parser.add_argument("--mode", choices=["all", "unix", "tcp", "spool", "blocking", "control"], default="all")
    parser.add_argument(
        "--expect-forwarding",
        choices=["full", "tcp-only", "spool-only"],
        default="full",
        help=(
            "Expected SSH server forwarding profile. full requires reverse Unix and TCP; "
            "tcp-only expects Unix forwarding to fail but TCP fallback to work; "
            "spool-only expects both live forwarding modes to fail and validates spool only."
        ),
    )
    parser.add_argument("--ssh-arg", action="append", default=[], help="Extra argument passed to ssh before the host")
    parser.add_argument("--keep-remote-temp", action="store_true", help="Do not remove the remote temp directory")
    args = parser.parse_args()

    repo = pathlib.Path(__file__).resolve().parents[1]
    hook_path = repo / "Sources" / "CodeIsland" / "Resources" / "codeisland-remote-hook.py"
    hook_source = hook_path.read_text(encoding="utf-8")
    remote_control_script = extract_remote_control_script(repo)

    ok = True
    for index, host in enumerate(args.hosts):
        if len(args.hosts) > 1:
            if index > 0:
                print()
            print(f"== {host} ==")
        ok = validate_host(args, hook_source, remote_control_script, host) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
