import XCTest

final class RemoteHookFallbackTests: XCTestCase {
    func testPermissionRequestFailsClosedWhenSocketUnavailable() throws {
        let result = try runRemoteHook(
            payload: #"{"hook_event_name":"PermissionRequest","session_id":"sess-perm","cwd":"/tmp/project","tool_name":"Bash","tool_input":{"command":"rm -rf build"}}"#
        )

        XCTAssertEqual(result.status, 0, result.stderr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        XCTAssertEqual(try permissionBehavior(from: json), "deny")
        XCTAssertFalse(try result.spoolContainsRecords())
    }

    func testNotificationQuestionFallsBackToEmptyNotificationWhenSocketUnavailable() throws {
        let result = try runRemoteHook(
            payload: #"{"hook_event_name":"Notification","session_id":"sess-question","cwd":"/tmp/project","question":"Continue?"}"#
        )

        XCTAssertEqual(result.status, 0, result.stderr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        let output = try XCTUnwrap(json["hookSpecificOutput"] as? [String: Any])
        XCTAssertEqual(output["hookEventName"] as? String, "Notification")
        XCTAssertNil(output["answer"])
        XCTAssertFalse(try result.spoolContainsRecords())
    }

    func testRemoteHookRejectsUnsignedPlainResponseForRemoteRequest() throws {
        let result = try runRemoteHook(
            payload: #"{"hook_event_name":"PermissionRequest","session_id":"sess-unsigned","cwd":"/tmp/project","tool_name":"Bash"}"#,
            socketResponseMode: "plain-allow"
        )

        XCTAssertEqual(result.status, 0, result.stderr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        XCTAssertEqual(try permissionBehavior(from: json), "deny")
        XCTAssertFalse(try result.spoolContainsRecords())
    }

    func testRemoteHookReadsLargeSignedResponseUntilEOF() throws {
        let result = try runRemoteHook(
            payload: #"{"hook_event_name":"PermissionRequest","session_id":"sess-large","cwd":"/tmp/project","tool_name":"Bash"}"#,
            socketResponseMode: "signed-large-allow"
        )

        XCTAssertEqual(result.status, 0, result.stderr)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.stdout) as? [String: Any])
        XCTAssertEqual(try permissionBehavior(from: json), "allow")
        let output = try XCTUnwrap(json["hookSpecificOutput"] as? [String: Any])
        let decision = try XCTUnwrap(output["decision"] as? [String: Any])
        let updatedInput = try XCTUnwrap(decision["updatedInput"] as? [String: Any])
        XCTAssertEqual((updatedInput["large"] as? String)?.count, 90_000)
        XCTAssertFalse(try result.spoolContainsRecords())
    }

    private func runRemoteHook(payload: String, socketResponseMode: String? = nil) throws -> HookRunResult {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("agent-notifier-hook-fallback-\(UUID().uuidString)")
        let authDir = tempHome
            .appendingPathComponent(".agent-notifier")
            .appendingPathComponent("hosts")
            .appendingPathComponent("host-1")
        try fm.createDirectory(at: authDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: authDir.path)
        let authPath = authDir.appendingPathComponent("auth.json")
        try #"{"host_id":"host-1","secret":"remote-secret","version":1}"#
            .write(to: authPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authPath.path)

        let hookPath = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Sources/CodeIsland/Resources/codeisland-remote-hook.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [hookPath.path]
        let socketPath = socketResponseMode == nil
            ? "/tmp/agent-notifier-missing-\(UUID().uuidString).sock"
            : "/tmp/an-\(UUID().uuidString.prefix(12)).sock"
        defer {
            if socketResponseMode != nil {
                try? fm.removeItem(atPath: socketPath)
            }
        }
        process.environment = [
            "HOME": tempHome.path,
            "CODEISLAND_REMOTE_HOST_ID": "host-1",
            "CODEISLAND_REMOTE_HOST_NAME": "devbox",
            "CODEISLAND_SOURCE": "claude",
            "CODEISLAND_SOCKET_PATH": socketPath,
        ]

        let server = try socketResponseMode.map { try startFakeSocketServer(socketPath: socketPath, mode: $0) }
        defer {
            if let server, server.process.isRunning {
                server.process.terminate()
            }
        }

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        stdin.fileHandleForWriting.write(Data(payload.utf8))
        try stdin.fileHandleForWriting.close()
        let stdoutData = stdout.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        server?.process.waitUntilExit()
        let serverStderr = server.map {
            String(data: $0.stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        } ?? ""

        return HookRunResult(
            status: process.terminationStatus,
            stdout: stdoutData,
            stderr: [
                String(data: stderrData, encoding: .utf8) ?? "",
                serverStderr,
            ].filter { !$0.isEmpty }.joined(separator: "\n"),
            tempHome: tempHome
        )
    }

    private func startFakeSocketServer(socketPath: String, mode: String) throws -> (process: Process, stderr: Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", Self.fakeServerScript, socketPath, mode]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        try waitForSocketFile(socketPath)
        return (process, stderr)
    }

    private func waitForSocketFile(_ path: String) throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) {
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw NSError(domain: "RemoteHookFallbackTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "fake socket server did not create \(path)"
        ])
    }

    private func permissionBehavior(from json: [String: Any]) throws -> String {
        let output = try XCTUnwrap(json["hookSpecificOutput"] as? [String: Any])
        let decision = try XCTUnwrap(output["decision"] as? [String: Any])
        return try XCTUnwrap(decision["behavior"] as? String)
    }

    private static let fakeServerScript = #"""
import base64
import hashlib
import hmac
import json
import os
import socket
import sys
import time

path, mode = sys.argv[1], sys.argv[2]
try:
    os.unlink(path)
except FileNotFoundError:
    pass

server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
server.listen(1)
conn, _ = server.accept()
chunks = []
while True:
    chunk = conn.recv(65536)
    if not chunk:
        break
    chunks.append(chunk)

request = json.loads(b"".join(chunks).decode("utf-8"))
if mode == "plain-allow":
    body = b'{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
elif mode == "signed-large-allow":
    protocol = "agent-notifier.remote.v2"
    secret = "remote-secret"
    request_auth = request["auth"]
    payload = json.dumps({
        "hookSpecificOutput": {
            "hookEventName": "PermissionRequest",
            "decision": {
                "behavior": "allow",
                "updatedInput": {"large": "x" * 90000},
            },
        },
    }, sort_keys=True, separators=(",", ":")).encode("utf-8")
    timestamp_ms = str(int(time.time() * 1000))
    nonce = "response-nonce"
    request_nonce = request_auth["nonce"]
    payload_hash = hashlib.sha256(payload).hexdigest()
    message = "\n".join([
        protocol,
        "response",
        request_auth["host_id"],
        request_auth["key_id"],
        timestamp_ms,
        nonce,
        payload_hash,
        request_nonce,
    ]).encode("utf-8")
    envelope = {
        "protocol": protocol,
        "payload_b64": base64.b64encode(payload).decode("ascii"),
        "auth": {
            "host_id": request_auth["host_id"],
            "key_id": request_auth["key_id"],
            "direction": "response",
            "ts_ms": timestamp_ms,
            "nonce": nonce,
            "request_nonce": request_nonce,
            "payload_sha256": payload_hash,
            "hmac_sha256": hmac.new(secret.encode("utf-8"), message, hashlib.sha256).hexdigest(),
        },
    }
    body = json.dumps(envelope, sort_keys=True, separators=(",", ":")).encode("utf-8")
else:
    body = b"{}"

conn.sendall(body[:32768])
conn.sendall(body[32768:])
conn.close()
server.close()
"""#
}

private struct HookRunResult {
    let status: Int32
    let stdout: Data
    let stderr: String
    let tempHome: URL

    func spoolContainsRecords() throws -> Bool {
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let spoolDir = tempHome
            .appendingPathComponent(".agent-notifier")
            .appendingPathComponent("spool")
            .appendingPathComponent("host-1")
        guard FileManager.default.fileExists(atPath: spoolDir.path) else {
            return false
        }
        return try !FileManager.default.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: nil).isEmpty
    }
}
