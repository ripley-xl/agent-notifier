import Foundation
import AgentNotifierCore

struct RemoteControlResult: Sendable, Equatable {
    let ok: Bool
    let message: String
}

struct RemoteControlTarget: Sendable, Equatable {
    enum Resolution: Sendable, Equatable {
        case success(RemoteControlTarget)
        case failure(RemoteControlResult)
    }

    enum Backend: Sendable, Equatable {
        case tmux(pane: String, tmuxEnv: String?)
        case zellij(paneID: String, sessionName: String?)
    }

    static let maxPromptBytes = 16 * 1024

    let hostID: String
    let source: String
    let backend: Backend

    static func resolve(session: SessionSnapshot) -> Resolution {
        guard session.isRemote, let hostID = trimmedNonEmpty(session.remoteHostId) else {
            return .failure(RemoteControlResult(ok: false, message: "Remote session required"))
        }
        guard session.status == .idle else {
            return .failure(RemoteControlResult(ok: false, message: "Session is not idle"))
        }
        guard session.source == "claude" || session.source == "codex" else {
            return .failure(RemoteControlResult(ok: false, message: "Remote prompt supports Claude and Codex first"))
        }
        if let pane = trimmedNonEmpty(session.tmuxPane) {
            return .success(RemoteControlTarget(
                hostID: hostID,
                source: session.source,
                backend: .tmux(pane: pane, tmuxEnv: trimmedNonEmpty(session.tmuxEnv))
            ))
        }
        if let paneID = trimmedNonEmpty(session.zellijPaneId) {
            return .success(RemoteControlTarget(
                hostID: hostID,
                source: session.source,
                backend: .zellij(paneID: paneID, sessionName: trimmedNonEmpty(session.zellijSessionName))
            ))
        }
        return .failure(RemoteControlResult(ok: false, message: "Remote pane metadata missing"))
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum RemoteControlRunner {
    static func sendPrompt(_ prompt: String, to target: RemoteControlTarget, host: RemoteHost) async -> RemoteControlResult {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RemoteControlResult(ok: false, message: "Prompt is empty")
        }
        guard trimmed.data(using: .utf8)?.count ?? 0 <= RemoteControlTarget.maxPromptBytes else {
            return RemoteControlResult(ok: false, message: "Prompt is too large")
        }
        guard !trimmed.contains("\u{0}") else {
            return RemoteControlResult(ok: false, message: "Prompt contains unsupported NUL byte")
        }

        let request = controlRequest(prompt: trimmed, target: target)
        guard let requestData = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return RemoteControlResult(ok: false, message: "Prompt encode failed")
        }
        let result = await RemoteInstaller.runSSH(
            host: host,
            command: "python3 -c \(shellSingleQuoted(remoteControlScript))",
            timeout: 12,
            stdinData: requestData
        )
        if result.ok {
            let message = result.stdoutSummary.isEmpty ? "Prompt sent" : result.stdoutSummary
            return RemoteControlResult(ok: true, message: message)
        }
        return RemoteControlResult(ok: false, message: "Prompt send failed: \(result.stderrSummary)")
    }

    static func controlRequest(prompt: String, target: RemoteControlTarget) -> [String: Any] {
        var request: [String: Any] = [
            "prompt": prompt,
            "source": target.source,
        ]
        switch target.backend {
        case .tmux(let pane, let tmuxEnv):
            request["mode"] = "tmux"
            request["tmux_pane"] = pane
            if let tmuxEnv { request["tmux_env"] = tmuxEnv }
        case .zellij(let paneID, let sessionName):
            request["mode"] = "zellij"
            request["zellij_pane_id"] = paneID
            if let sessionName { request["zellij_session_name"] = sessionName }
        }
        return request
    }

    static let remoteControlScript = #"""
import json
import os
import re
import shutil
import subprocess
import sys

MAX_PROMPT_BYTES = 16 * 1024

def fail(message, code=1):
    print(message, file=sys.stderr)
    sys.exit(code)

def run(args, input_bytes=None, env=None, check=True):
    result = subprocess.run(
        args,
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=env,
    )
    if check and result.returncode != 0:
        stderr = result.stderr.decode("utf-8", "replace").strip()
        fail(stderr or f"{args[0]} exited {result.returncode}", result.returncode)
    return result

def non_empty(value):
    return value if isinstance(value, str) and value.strip() else None

try:
    request = json.load(sys.stdin)
except Exception as exc:
    fail(f"bad request: {exc}")

prompt = non_empty(request.get("prompt"))
if not prompt:
    fail("prompt is empty")
prompt_bytes = prompt.encode("utf-8")
if len(prompt_bytes) > MAX_PROMPT_BYTES:
    fail("prompt is too large")
if "\x00" in prompt:
    fail("prompt contains unsupported NUL byte")

mode = request.get("mode")

if mode == "tmux":
    tmux = shutil.which("tmux")
    if not tmux:
        fail("tmux not found")
    pane = non_empty(request.get("tmux_pane"))
    if not pane:
        fail("tmux pane missing")
    env = os.environ.copy()
    tmux_env = non_empty(request.get("tmux_env"))
    if tmux_env:
        env["TMUX"] = tmux_env
    buffer_name = "agent-notifier-" + re.sub(r"[^A-Za-z0-9_.-]", "-", pane).strip("-")[:48]
    if buffer_name == "agent-notifier-":
        buffer_name = "agent-notifier-buffer"
    try:
        run([tmux, "load-buffer", "-b", buffer_name, "-"], input_bytes=prompt_bytes, env=env)
        run([tmux, "paste-buffer", "-b", buffer_name, "-t", pane], env=env)
        run([tmux, "send-keys", "-t", pane, "Enter"], env=env)
    finally:
        run([tmux, "delete-buffer", "-b", buffer_name], env=env, check=False)
    print("Prompt sent via tmux")
elif mode == "zellij":
    zellij = shutil.which("zellij")
    if not zellij:
        fail("zellij not found")
    pane_id = non_empty(request.get("zellij_pane_id"))
    if not pane_id:
        fail("zellij pane missing")
    base = [zellij]
    session_name = non_empty(request.get("zellij_session_name"))
    if session_name:
        base += ["--session", session_name]
    run(base + ["action", "write-chars", "-p", pane_id, prompt])
    run(base + ["action", "write", "-p", pane_id, "10"])
    print("Prompt sent via zellij")
else:
    fail("unsupported remote control mode")
"""#

    private static func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    }
}

@MainActor
enum RemoteControlManager {
    static func sendPrompt(_ prompt: String, to session: SessionSnapshot) async -> RemoteControlResult {
        let targetResult = RemoteControlTarget.resolve(session: session)
        let target: RemoteControlTarget
        switch targetResult {
        case .success(let value):
            target = value
        case .failure(let result):
            return result
        }

        guard let host = RemoteManager.shared.host(id: target.hostID) else {
            return RemoteControlResult(ok: false, message: "Remote host not configured")
        }
        return await RemoteControlRunner.sendPrompt(prompt, to: target, host: host)
    }
}
