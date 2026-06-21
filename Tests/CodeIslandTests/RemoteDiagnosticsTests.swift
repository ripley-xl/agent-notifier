import XCTest
@testable import AgentNotifier

final class RemoteDiagnosticsTests: XCTestCase {
    func testTransportModeDiagnosticNamesAreStable() {
        XCTAssertEqual(RemoteTransportMode.disconnected.diagnosticName, "disconnected")
        XCTAssertEqual(RemoteTransportMode.connecting.diagnosticName, "connecting")
        XCTAssertEqual(RemoteTransportMode.liveUnixSocket(path: "/tmp/events.sock").diagnosticName, "live_unix_socket")
        XCTAssertEqual(RemoteTransportMode.liveTCPFallback(endpoint: "127.0.0.1:51234").diagnosticName, "live_tcp_fallback")
        XCTAssertEqual(RemoteTransportMode.spool(failureMessage: "forwarding disabled").diagnosticName, "spool")
        XCTAssertEqual(RemoteTransportMode.failed("ssh failed").diagnosticName, "failed")
    }

    func testDiagnosticsReportRedactsSensitiveLocalPaths() {
        let host = RemoteHost(
            id: "host-1",
            name: "devbox",
            host: "example.com",
            user: "alice",
            port: 2222,
            identityFile: "/Users/alice/.ssh/id_ed25519",
            extraSSHArguments: ["-F", "/Users/alice/.ssh/config", "-J", "bastion"],
            autoConnect: true,
            authSocket: "/Users/alice/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"
        )
        let snapshot = RemoteHostDiagnosticsSnapshot(
            host: host,
            connectionStatus: "failed: identity /Users/alice/.ssh/id_ed25519 rejected",
            transportMode: .spool(failureMessage: "agent /Users/alice/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock missing"),
            healthStatus: .failed("identity /Users/alice/.ssh/id_ed25519 rejected"),
            endpoint: .tcpLoopback(host: "127.0.0.1", port: 51234),
            installRunning: false,
            lastMessage: "Identity /Users/alice/.ssh/id_ed25519 failed; agent /Users/alice/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock missing",
            remoteSecretConfigured: true,
            spoolDrainActive: true,
            healthProbeActive: true,
            reconnectAttempt: 2,
            reconnectMaxAttempts: 10
        )

        let report = snapshot.markdownReport(generatedAt: Date(timeIntervalSince1970: 0))

        XCTAssertTrue(report.contains("Host ID: host-1"))
        XCTAssertTrue(report.contains("Identity file: configured (id_ed25519)"))
        XCTAssertTrue(report.contains("Extra SSH options: configured (4 arg(s), redacted)"))
        XCTAssertTrue(report.contains("SSH_AUTH_SOCK: configured"))
        XCTAssertTrue(report.contains("Remote secret: configured (redacted)"))
        XCTAssertTrue(report.contains("Transport mode: spool"))
        XCTAssertTrue(report.contains("Health status: failed"))
        XCTAssertTrue(report.contains("Health monitor: active"))
        XCTAssertTrue(report.contains("Reconnect attempt: 2/10"))
        XCTAssertFalse(report.contains("/Users/alice/.ssh/id_ed25519"))
        XCTAssertFalse(report.contains("/Users/alice/.ssh/config"))
        XCTAssertFalse(report.contains("/Users/alice/Library/Group Containers"))
    }

    func testFailureAdviceClassifiesCommonSSHErrors() {
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "ssh: Could not resolve hostname devbox: nodename nor servname provided",
            ])?.category,
            "ssh_dns"
        )
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "Permission denied (publickey).",
            ])?.category,
            "ssh_auth"
        )
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "remote port forwarding failed for listen path /tmp/agent-notifier/events.sock",
            ])?.category,
            "reverse_unix_socket"
        )
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "Health probe failed: host mismatch",
            ])?.category,
            "remote_health_probe"
        )
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "Upload failed: scp: Permission denied",
            ])?.category,
            "remote_hook_install"
        )
        XCTAssertEqual(
            RemoteFailureAdvice.classify(messages: [
                "Remote hook endpoint missing",
                "Remote auth secret missing",
            ])?.category,
            "remote_hook_install"
        )
    }

    func testDiagnosticsReportIncludesFailureAdvice() {
        let host = RemoteHost(
            id: "host-2",
            name: "devbox",
            host: "devbox",
            user: "alice"
        )
        let snapshot = RemoteHostDiagnosticsSnapshot(
            host: host,
            connectionStatus: "failed: Permission denied (publickey).",
            transportMode: .failed("Permission denied (publickey)."),
            healthStatus: .failed("Permission denied (publickey)."),
            endpoint: nil,
            installRunning: false,
            lastMessage: "Permission denied (publickey).",
            remoteSecretConfigured: false,
            spoolDrainActive: false,
            healthProbeActive: false,
            reconnectAttempt: nil,
            reconnectMaxAttempts: 10
        )

        let report = snapshot.markdownReport(generatedAt: Date(timeIntervalSince1970: 0))

        XCTAssertTrue(report.contains("## Suggested next step"))
        XCTAssertTrue(report.contains("Failure category: ssh_auth"))
        XCTAssertTrue(report.contains("Likely cause: SSH authentication failed"))
        XCTAssertTrue(report.contains("Suggested action: Check the SSH key"))
    }
}
