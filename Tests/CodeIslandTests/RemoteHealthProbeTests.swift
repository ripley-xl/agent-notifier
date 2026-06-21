import XCTest
@testable import AgentNotifier

final class RemoteHealthProbeTests: XCTestCase {
    func testSSHArgumentsIncludePerHostExtraSSHArgumentsBeforeTarget() throws {
        let host = RemoteHost(
            name: "devbox",
            host: "example.com",
            user: "alice",
            port: 2200,
            identityFile: "~/.ssh/dev",
            extraSSHArguments: ["-J", "bastion", "-o", "UserKnownHostsFile=/tmp/known_hosts"]
        )

        let args = RemoteInstaller.sshArguments(host: host)

        let jumpIndex = try XCTUnwrap(args.firstIndex(of: "-J"))
        let targetIndex = try XCTUnwrap(args.firstIndex(of: "alice@example.com"))
        XCTAssertLessThan(jumpIndex, targetIndex)
        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2200"))
        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("~/.ssh/dev"))
        XCTAssertTrue(args.contains("bastion"))
        XCTAssertTrue(args.contains("UserKnownHostsFile=/tmp/known_hosts"))
    }

    func testSSHArgumentsDisableAgentForwardingByDefault() {
        let host = RemoteHost(name: "devbox", host: "example.com", user: "alice")
        let args = RemoteInstaller.sshArguments(host: host)

        XCTAssertTrue(args.contains("ForwardAgent=no"))
    }

    func testSSHArgumentsDisableConfiguredForwardingsForShortExec() {
        let host = RemoteHost(name: "devbox", host: "example.com", user: "alice")
        let args = RemoteInstaller.sshArguments(host: host)

        XCTAssertTrue(args.contains("ClearAllForwardings=yes"))
    }

    func testSSHArgumentsStripUnsafeAgentForwardingExtras() {
        var host = RemoteHost(name: "devbox", host: "example.com", user: "alice")
        host.extraSSHArguments = [
            "-A",
            "-o", "ForwardAgent=yes",
            "-oForwardAgent=/tmp/agent.sock",
            "-J", "bastion",
        ]

        let args = RemoteInstaller.sshArguments(host: host)

        XCTAssertTrue(args.contains("ForwardAgent=no"))
        XCTAssertFalse(args.contains("-A"))
        XCTAssertFalse(args.contains("ForwardAgent=yes"))
        XCTAssertFalse(args.contains("ForwardAgent=/tmp/agent.sock"))
        XCTAssertTrue(args.contains("-J"))
        XCTAssertTrue(args.contains("bastion"))
    }

    func testHealthProbeCommandUsesUnixEndpointWithoutSecret() {
        let host = RemoteHost(
            id: "host-1",
            name: "devbox",
            host: "example.com",
            user: "alice"
        )

        let command = RemoteInstaller.remoteHealthProbeCommand(
            host: host,
            remoteEndpoint: .unixSocket(path: "/tmp/agent-notifier-501-host-1/events.sock")
        )

        XCTAssertTrue(command.contains("CODEISLAND_REMOTE_HOST_ID='host-1'"))
        XCTAssertTrue(command.contains("CODEISLAND_REMOTE_HOST_NAME='devbox'"))
        XCTAssertTrue(command.contains("CODEISLAND_SOCKET_PATH='/tmp/agent-notifier-501-host-1/events.sock'"))
        XCTAssertTrue(command.contains("CODEISLAND_TIMEOUT_SECONDS='5'"))
        XCTAssertTrue(command.contains("python3 ~/.agent-notifier/agent-notifier-remote-hook.py --health"))
        XCTAssertFalse(command.contains("secret"))
    }

    func testHealthProbeCommandUsesTCPEndpoint() {
        let host = RemoteHost(
            id: "host-1",
            name: "devbox",
            host: "example.com",
            user: "alice"
        )

        let command = RemoteInstaller.remoteHealthProbeCommand(
            host: host,
            remoteEndpoint: .tcpLoopback(host: "127.0.0.1", port: 51234)
        )

        XCTAssertTrue(command.contains("CODEISLAND_TCP_ENDPOINT='127.0.0.1:51234'"))
        XCTAssertFalse(command.contains("CODEISLAND_SOCKET_PATH="))
    }

    func testParseHealthProbeAcceptsExpectedHost() {
        let result = RemoteInstaller.parseHealthProbe(
            stdout: #"{"host_id":"host-1","ok":true,"type":"agent-notifier-health"}"#,
            expectedHostID: "host-1"
        )

        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.hostID, "host-1")
        XCTAssertEqual(result.message, "signed health probe ok")
    }

    func testParseHealthProbeRejectsHostMismatch() {
        let result = RemoteInstaller.parseHealthProbe(
            stdout: #"{"host_id":"host-2","ok":true,"type":"agent-notifier-health"}"#,
            expectedHostID: "host-1"
        )

        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.hostID, "host-2")
        XCTAssertEqual(result.message, "health probe host mismatch")
    }

    func testRemoteHomeOverrideOnlyAppliesInSmokeMode() {
        let command = "python3 - <<'PY'\nprint('ok')\nPY"

        XCTAssertEqual(
            RemoteInstaller.commandForRemoteExecution(
                command,
                environment: ["AGENT_NOTIFIER_REMOTE_HOME_OVERRIDE": "/tmp/remote home"]
            ),
            command
        )

        XCTAssertEqual(
            RemoteInstaller.commandForRemoteExecution(
                command,
                environment: [
                    "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET": "/tmp/control.sock",
                    "AGENT_NOTIFIER_REMOTE_HOME_OVERRIDE": "/tmp/remote home",
                ]
            ),
            "HOME='/tmp/remote home' \(command)"
        )

        XCTAssertEqual(
            RemoteInstaller.commandForRemoteExecution(
                "CODEISLAND_SOURCE='agent-notifier' python3 ~/.agent-notifier/agent-notifier-remote-hook.py --health",
                environment: [
                    "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET": "/tmp/control.sock",
                    "AGENT_NOTIFIER_REMOTE_HOME_OVERRIDE": "/tmp/remote home",
                ]
            ),
            "HOME='/tmp/remote home' CODEISLAND_SOURCE='agent-notifier' python3 '/tmp/remote home/.agent-notifier/agent-notifier-remote-hook.py' --health"
        )
    }
}
