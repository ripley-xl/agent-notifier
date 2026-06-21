import XCTest
@testable import AgentNotifier

final class RemoteHostTests: XCTestCase {
    func testHostScopedRuntimeIdentifierKeepsSameHostnameIsolated() {
        let first = RemoteHost(id: "host-alpha", name: "devbox a", host: "example.com", user: "alice")
        let second = RemoteHost(id: "host-beta", name: "devbox b", host: "example.com", user: "alice")

        XCTAssertNotEqual(first.remoteRuntimeIdentifier, second.remoteRuntimeIdentifier)
        XCTAssertNotEqual(first.remoteSocketPath, second.remoteSocketPath)
        XCTAssertTrue(first.remoteSocketPath.contains("agent-notifier-host-alpha"))
        XCTAssertTrue(second.remoteSocketPath.contains("agent-notifier-host-beta"))
    }

    func testRuntimeIdentifierSanitizesUnsafeHostIDs() {
        let host = RemoteHost(id: #"team/dev box:"west""#, name: "devbox", host: "example.com")

        XCTAssertEqual(host.remoteRuntimeIdentifier, "team-dev-box-west")
        XCTAssertEqual(host.remoteSocketPath, "/tmp/agent-notifier-team-dev-box-west/events.sock")
    }

    func testLegacyDecodeDefaultsExtraSSHArgumentsToEmptyArray() throws {
        let json = """
        {
          "id": "host-1",
          "name": "devbox",
          "host": "example.com",
          "user": "alice",
          "identityFile": "",
          "autoConnect": true
        }
        """

        let host = try JSONDecoder().decode(RemoteHost.self, from: Data(json.utf8))

        XCTAssertEqual(host.extraSSHArguments, [])
        XCTAssertEqual(host.authSocket, "")
    }

    func testDraftBuildsRemoteHostWithExplicitOverrides() {
        let draft = RemoteHostDraft(
            name: "devbox",
            host: "example.com",
            user: "alice",
            port: 22,
            identityFile: "~/.ssh/id_ed25519",
            extraSSHArguments: ["-J", "bastion"]
        )

        let host = draft.remoteHost(
            name: "prod",
            user: "bob",
            port: 2200,
            identityFile: "~/.ssh/prod",
            extraSSHArguments: ["-o", "UserKnownHostsFile=/tmp/known_hosts"],
            autoConnect: true,
            authSocket: "/tmp/agent.sock"
        )

        XCTAssertEqual(host.name, "prod")
        XCTAssertEqual(host.sshTarget, "bob@example.com")
        XCTAssertEqual(host.port, 2200)
        XCTAssertEqual(host.identityFile, "~/.ssh/prod")
        XCTAssertEqual(host.extraSSHArguments, ["-J", "bastion", "-o", "UserKnownHostsFile=/tmp/known_hosts"])
        XCTAssertTrue(host.autoConnect)
        XCTAssertEqual(host.authSocket, "/tmp/agent.sock")
    }

    func testRemoteHostSanitizesAgentForwardingArguments() {
        let host = RemoteHost(
            name: "devbox",
            host: "example.com",
            extraSSHArguments: [
                "-A",
                "-AN",
                "-o", "ForwardAgent=yes",
                "-oForwardAgent=/tmp/agent.sock",
                "-o", "UserKnownHostsFile=/tmp/known_hosts",
                "-J", "bastion",
            ]
        )

        XCTAssertEqual(host.extraSSHArguments, [
            "-N",
            "-o", "UserKnownHostsFile=/tmp/known_hosts",
            "-J", "bastion",
        ])
    }

    func testRemoteHostDecodeSanitizesLegacyAgentForwardingArguments() throws {
        let json = """
        {
          "id": "host-1",
          "name": "devbox",
          "host": "example.com",
          "user": "alice",
          "identityFile": "",
          "extraSSHArguments": ["-A", "-o", "ForwardAgent yes", "-J", "bastion"],
          "autoConnect": true
        }
        """

        let host = try JSONDecoder().decode(RemoteHost.self, from: Data(json.utf8))

        XCTAssertEqual(host.extraSSHArguments, ["-J", "bastion"])
    }
}
