import XCTest
import AgentNotifierCore
@testable import AgentNotifier

final class RemoteControlRunnerTests: XCTestCase {
    func testResolveRejectsLocalSession() {
        var session = SessionSnapshot()
        session.status = .idle
        session.source = "claude"
        session.tmuxPane = "%1"

        guard case .failure(let result) = RemoteControlTarget.resolve(session: session) else {
            XCTFail("Expected local session rejection")
            return
        }
        XCTAssertEqual(result.message, "Remote session required")
    }

    func testResolveRejectsBusySession() {
        var session = remoteSession()
        session.status = .running

        guard case .failure(let result) = RemoteControlTarget.resolve(session: session) else {
            XCTFail("Expected busy session rejection")
            return
        }
        XCTAssertEqual(result.message, "Session is not idle")
    }

    func testResolveBuildsTmuxTarget() {
        var session = remoteSession()
        session.tmuxPane = "%42"
        session.tmuxEnv = "/tmp/tmux-501/default,123,0"

        guard case .success(let target) = RemoteControlTarget.resolve(session: session) else {
            XCTFail("Expected tmux target")
            return
        }
        XCTAssertEqual(target.hostID, "host-1")
        XCTAssertEqual(target.backend, .tmux(pane: "%42", tmuxEnv: "/tmp/tmux-501/default,123,0"))
    }

    func testResolveBuildsZellijTargetWhenTmuxMissing() {
        var session = remoteSession(source: "codex")
        session.zellijPaneId = "terminal_17"
        session.zellijSessionName = "work"

        guard case .success(let target) = RemoteControlTarget.resolve(session: session) else {
            XCTFail("Expected zellij target")
            return
        }
        XCTAssertEqual(target.hostID, "host-1")
        XCTAssertEqual(target.backend, .zellij(paneID: "terminal_17", sessionName: "work"))
    }

    func testControlRequestCarriesPromptAndTmuxMetadata() throws {
        let target = RemoteControlTarget(
            hostID: "host-1",
            source: "claude",
            backend: .tmux(pane: "%42", tmuxEnv: "/tmp/tmux-501/default,123,0")
        )

        let request = RemoteControlRunner.controlRequest(prompt: "continue", target: target)

        XCTAssertEqual(request["mode"] as? String, "tmux")
        XCTAssertEqual(request["prompt"] as? String, "continue")
        XCTAssertEqual(request["tmux_pane"] as? String, "%42")
        XCTAssertEqual(request["tmux_env"] as? String, "/tmp/tmux-501/default,123,0")
    }

    func testRemoteControlPythonScriptCompiles() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import sys; compile(sys.stdin.read(), '<stdin>', 'exec')"]
        let stdin = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = Pipe()
        process.standardError = stderr

        try process.run()
        stdin.fileHandleForWriting.write(Data(RemoteControlRunner.remoteControlScript.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()

        let errorOutput = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, errorOutput)
    }

    func testRemoteControlPythonScriptDrivesTmuxWithPromptOnStdin() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-notifier-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logPath = tempDir.appendingPathComponent("tmux.log").path
        let promptPath = tempDir.appendingPathComponent("prompt.txt").path
        let fakeTmux = tempDir.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> "$AGENT_NOTIFIER_TMUX_LOG"
        if [ "$1" = "load-buffer" ]; then
          cat > "$AGENT_NOTIFIER_TMUX_PROMPT"
        fi
        exit 0
        """.write(to: fakeTmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeTmux.path)

        let request = RemoteControlRunner.controlRequest(
            prompt: "please continue",
            target: RemoteControlTarget(
                hostID: "host-1",
                source: "claude",
                backend: .tmux(pane: "%42", tmuxEnv: "/tmp/tmux-501/default,123,0")
            )
        )

        let output = try runRemoteControlScript(
            request: request,
            extraEnvironment: [
                "PATH": "\(tempDir.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
                "AGENT_NOTIFIER_TMUX_LOG": logPath,
                "AGENT_NOTIFIER_TMUX_PROMPT": promptPath,
            ]
        )

        XCTAssertTrue(output.stdout.contains("Prompt sent via tmux"))
        XCTAssertEqual(try String(contentsOfFile: promptPath), "please continue")
        let log = try String(contentsOfFile: logPath)
        XCTAssertTrue(log.contains("load-buffer -b agent-notifier-42 -"))
        XCTAssertTrue(log.contains("paste-buffer -b agent-notifier-42 -t %42"))
        XCTAssertTrue(log.contains("send-keys -t %42 Enter"))
        XCTAssertTrue(log.contains("delete-buffer -b agent-notifier-42"))
    }

    func testRemoteControlPythonScriptDrivesZellijBySessionAndPane() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-notifier-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logPath = tempDir.appendingPathComponent("zellij.log").path
        let fakeZellij = tempDir.appendingPathComponent("zellij")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> "$AGENT_NOTIFIER_ZELLIJ_LOG"
        exit 0
        """.write(to: fakeZellij, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeZellij.path)

        let request = RemoteControlRunner.controlRequest(
            prompt: "hello agent",
            target: RemoteControlTarget(
                hostID: "host-1",
                source: "codex",
                backend: .zellij(paneID: "terminal_17", sessionName: "work")
            )
        )

        let output = try runRemoteControlScript(
            request: request,
            extraEnvironment: [
                "PATH": "\(tempDir.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
                "AGENT_NOTIFIER_ZELLIJ_LOG": logPath,
            ]
        )

        XCTAssertTrue(output.stdout.contains("Prompt sent via zellij"))
        let log = try String(contentsOfFile: logPath)
        XCTAssertTrue(log.contains("--session work action write-chars -p terminal_17 hello agent"))
        XCTAssertTrue(log.contains("--session work action write -p terminal_17 10"))
    }

    private func remoteSession(source: String = "claude") -> SessionSnapshot {
        var session = SessionSnapshot()
        session.status = .idle
        session.source = source
        session.remoteHostId = "host-1"
        session.remoteHostName = "devbox"
        return session
    }

    private func runRemoteControlScript(
        request: [String: Any],
        extraEnvironment: [String: String]
    ) throws -> (stdout: String, stderr: String) {
        let requestData = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", RemoteControlRunner.remoteControlScript]
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in extraEnvironment {
            environment[key] = value
        }
        process.environment = environment
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        stdin.fileHandleForWriting.write(requestData)
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()

        let out = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, err)
        return (out, err)
    }
}
