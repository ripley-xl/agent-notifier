import Darwin
import Foundation
import XCTest
@testable import AgentNotifier

@MainActor
final class SSHForwarderTests: XCTestCase {

    // MARK: - cleanupArguments

    func testCleanupArgumentsBasic() {
        let host = RemoteHost(name: "test", host: "192.168.1.10", user: "alice")
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        XCTAssertEqual(args, [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "alice@192.168.1.10", "rm", "-f", "/tmp/codeisland-501.sock",
        ])
    }

    func testCleanupArgumentsIncludesIdentityFile() {
        let host = RemoteHost(
            name: "test",
            host: "192.168.1.10",
            user: "alice",
            identityFile: "~/.ssh/id_ed25519"
        )
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("~/.ssh/id_ed25519"))
        // -i must appear before the target
        let iIndex = args.firstIndex(of: "-i")!
        let targetIndex = args.firstIndex(of: "alice@192.168.1.10")!
        XCTAssertLessThan(iIndex, targetIndex)
    }

    func testCleanupArgumentsIncludesPort() {
        let host = RemoteHost(name: "test", host: "192.168.1.10", user: "alice", port: 2222)
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
    }

    func testCleanupArgumentsIncludesPortAndIdentity() {
        let host = RemoteHost(
            name: "test",
            host: "example.com",
            user: "bob",
            port: 2222,
            identityFile: "/Users/bob/.ssh/id_rsa"
        )
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-1000.sock")

        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("/Users/bob/.ssh/id_rsa"))
        // Last three elements are always: target, "rm", "-f", socketPath
        let suffix = args.suffix(4)
        XCTAssertEqual(Array(suffix), ["bob@example.com", "rm", "-f", "/tmp/codeisland-1000.sock"])
    }

    func testCleanupArgumentsTrimsIdentityWhitespace() {
        let host = RemoteHost(
            name: "test",
            host: "192.168.1.10",
            user: "alice",
            identityFile: "  ~/.ssh/id_ed25519  "
        )
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        // Should include -i with trimmed value
        let iIndex = args.firstIndex(of: "-i")!
        XCTAssertEqual(args[iIndex + 1], "~/.ssh/id_ed25519")
    }

    func testCleanupArgumentsEmptyIdentityOmitted() {
        let host = RemoteHost(name: "test", host: "192.168.1.10", user: "alice", identityFile: "")
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        XCTAssertFalse(args.contains("-i"))
    }

    func testCleanupArgumentsEmptyPortOmitted() {
        let host = RemoteHost(name: "test", host: "192.168.1.10", user: "alice")
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-501.sock")

        XCTAssertFalse(args.contains("-p"))
    }

    func testCleanupArgumentsAlwaysIncludesRm() {
        let host = RemoteHost(name: "test", host: "10.0.0.1", user: "root")
        let socketPath = "/tmp/codeisland-0.sock"
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: socketPath)

        // Must contain: rm -f <socketPath>
        let rmIndex = args.firstIndex(of: "rm")!
        XCTAssertEqual(args[rmIndex + 1], "-f")
        XCTAssertEqual(args[rmIndex + 2], socketPath)
    }

    func testCleanupArgumentsBatchModeAlwaysOn() {
        let host = RemoteHost(name: "test", host: "10.0.0.1", user: "root")
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-0.sock")

        XCTAssertTrue(args.contains("BatchMode=yes"))
        XCTAssertTrue(args.contains("ConnectTimeout=5"))
    }

    func testCleanupArgumentsDisableConfiguredForwardingsForShortExec() {
        let host = RemoteHost(name: "test", host: "10.0.0.1", user: "root")
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-0.sock")

        XCTAssertTrue(args.contains("ClearAllForwardings=yes"))
    }

    func testForwarderSSHPathsDisableAgentForwardingByDefault() {
        let host = RemoteHost(name: "test", host: "example.com", user: "alice")

        XCTAssertTrue(SSHForwarder.cleanupArguments(
            host: host,
            remoteSocketPath: "/tmp/codeisland-0.sock"
        ).contains("ForwardAgent=no"))
        XCTAssertTrue(SSHForwarder.tunnelArguments(
            host: host,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/remote.sock"
        ).contains("ForwardAgent=no"))
        XCTAssertTrue(SSHForwarder.tcpFallbackArguments(
            host: host,
            localPort: 50123,
            remotePort: 51234
        ).contains("ForwardAgent=no"))
    }

    func testLongLivedTunnelArgumentsUseKeepaliveAndConnectTimeout() {
        let host = RemoteHost(name: "test", host: "example.com", user: "alice")

        for args in [
            SSHForwarder.tunnelArguments(host: host, localSocketPath: "/tmp/local.sock", remoteSocketPath: "/tmp/remote.sock"),
            SSHForwarder.tcpFallbackArguments(host: host, localPort: 50123, remotePort: 51234),
        ] {
            XCTAssertTrue(args.contains("ConnectTimeout=10"))
            XCTAssertTrue(args.contains("ServerAliveInterval=15"))
            XCTAssertTrue(args.contains("ServerAliveCountMax=2"))
        }
    }

    func testForwarderSSHPathsStripUnsafeAgentForwardingExtras() {
        var host = RemoteHost(name: "test", host: "example.com", user: "alice")
        host.extraSSHArguments = [
            "-A",
            "-o", "ForwardAgent=yes",
            "-oForwardAgent=/tmp/agent.sock",
            "-J", "bastion",
        ]

        for args in [
            SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-0.sock"),
            SSHForwarder.tunnelArguments(host: host, localSocketPath: "/tmp/local.sock", remoteSocketPath: "/tmp/remote.sock"),
            SSHForwarder.tcpFallbackArguments(host: host, localPort: 50123, remotePort: 51234),
        ] {
            XCTAssertTrue(args.contains("ForwardAgent=no"))
            XCTAssertFalse(args.contains("-A"))
            XCTAssertFalse(args.contains("ForwardAgent=yes"))
            XCTAssertFalse(args.contains("ForwardAgent=/tmp/agent.sock"))
            XCTAssertTrue(args.contains("-J"))
            XCTAssertTrue(args.contains("bastion"))
        }
    }

    func testTunnelFailureFallbackOnlyRunsDuringInitialConnect() {
        XCTAssertTrue(SSHForwarder.shouldTryFallbackAfterTunnelFailure(status: .connecting))
        XCTAssertFalse(SSHForwarder.shouldTryFallbackAfterTunnelFailure(status: .connected))
        XCTAssertFalse(SSHForwarder.shouldTryFallbackAfterTunnelFailure(status: .disconnected))
        XCTAssertFalse(SSHForwarder.shouldTryFallbackAfterTunnelFailure(status: .failed("network down")))
    }

    func testCleanupArgumentsIncludePerHostExtraSSHArgumentsBeforeTarget() throws {
        let host = RemoteHost(
            name: "test",
            host: "example.com",
            user: "alice",
            extraSSHArguments: ["-J", "bastion", "-o", "UserKnownHostsFile=/tmp/known_hosts"]
        )
        let args = SSHForwarder.cleanupArguments(host: host, remoteSocketPath: "/tmp/codeisland-0.sock")

        let jumpIndex = try XCTUnwrap(args.firstIndex(of: "-J"))
        let targetIndex = try XCTUnwrap(args.firstIndex(of: "alice@example.com"))
        XCTAssertLessThan(jumpIndex, targetIndex)
        XCTAssertTrue(args.contains("bastion"))
        XCTAssertTrue(args.contains("UserKnownHostsFile=/tmp/known_hosts"))
    }

    // MARK: - tunnelArguments

    func testTunnelArgumentsUsePrivateRemoteSocketMask() {
        let host = RemoteHost(name: "test", host: "10.0.0.1", user: "root")

        let args = SSHForwarder.tunnelArguments(
            host: host,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/agent-notifier-1000-host/events.sock"
        )

        XCTAssertTrue(args.contains("StreamLocalBindMask=0177"))
        XCTAssertFalse(args.contains("StreamLocalBindMask=0000"))
        XCTAssertTrue(args.contains("-R"))
        XCTAssertTrue(args.contains("/tmp/agent-notifier-1000-host/events.sock:/tmp/local.sock"))
    }

    func testSmokeSSHArgumentsOnlyApplyWhenSmokeControlIsActive() throws {
        let encoded = try smokeSSHArgsBase64(["-F", "/tmp/ssh config"])

        XCTAssertEqual(
            RemoteSmokeSSHArguments.arguments(environment: [
                "AGENT_NOTIFIER_SMOKE_SSH_ARGS_B64": encoded,
            ]),
            []
        )
        XCTAssertEqual(
            RemoteSmokeSSHArguments.arguments(environment: [
                "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET": "/tmp/control.sock",
                "AGENT_NOTIFIER_SMOKE_SSH_ARGS_B64": encoded,
            ]),
            ["-F", "/tmp/ssh config"]
        )
    }

    func testSmokeSSHArgumentsStripAgentForwarding() throws {
        let encoded = try smokeSSHArgsBase64([
            "-A",
            "-o", "ForwardAgent=yes",
            "-oForwardAgent=/tmp/agent.sock",
            "-F", "/tmp/ssh config",
        ])

        XCTAssertEqual(
            RemoteSmokeSSHArguments.arguments(environment: [
                "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET": "/tmp/control.sock",
                "AGENT_NOTIFIER_SMOKE_SSH_ARGS_B64": encoded,
            ]),
            ["-F", "/tmp/ssh config"]
        )
    }

    func testTunnelArgumentsIncludeSmokeSSHArgsBeforeRemoteSpec() throws {
        let host = RemoteHost(name: "test", host: "example.com", user: "alice")
        let environment = [
            "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET": "/tmp/control.sock",
            "AGENT_NOTIFIER_SMOKE_SSH_ARGS_B64": try smokeSSHArgsBase64([
                "-F", "/tmp/ssh config",
                "-o", "UserKnownHostsFile=/tmp/known_hosts",
            ]),
        ]

        let args = SSHForwarder.tunnelArguments(
            host: host,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/remote.sock",
            environment: environment
        )

        XCTAssertTrue(args.contains("-F"))
        XCTAssertTrue(args.contains("/tmp/ssh config"))
        XCTAssertTrue(args.contains("UserKnownHostsFile=/tmp/known_hosts"))
        let sshConfigIndex = try XCTUnwrap(args.firstIndex(of: "-F"))
        let remoteSpecIndex = try XCTUnwrap(args.firstIndex(of: "-R"))
        let targetIndex = try XCTUnwrap(args.firstIndex(of: "alice@example.com"))
        XCTAssertLessThan(sshConfigIndex, remoteSpecIndex)
        XCTAssertLessThan(remoteSpecIndex, targetIndex)
    }

    func testTunnelArgumentsIncludePerHostExtraSSHArgumentsBeforeRemoteSpec() throws {
        let host = RemoteHost(
            name: "test",
            host: "example.com",
            user: "alice",
            extraSSHArguments: ["-F", "/tmp/ssh_config", "-J", "bastion"]
        )

        let args = SSHForwarder.tunnelArguments(
            host: host,
            localSocketPath: "/tmp/local.sock",
            remoteSocketPath: "/tmp/remote.sock"
        )

        let configIndex = try XCTUnwrap(args.firstIndex(of: "-F"))
        let remoteSpecIndex = try XCTUnwrap(args.firstIndex(of: "-R"))
        let targetIndex = try XCTUnwrap(args.firstIndex(of: "alice@example.com"))
        XCTAssertLessThan(configIndex, remoteSpecIndex)
        XCTAssertLessThan(remoteSpecIndex, targetIndex)
        XCTAssertTrue(args.contains("/tmp/ssh_config"))
        XCTAssertTrue(args.contains("bastion"))
    }

    func testTCPFallbackArgumentsBindRemoteLoopbackOnly() {
        let host = RemoteHost(
            name: "test",
            host: "example.com",
            user: "alice",
            port: 2222,
            identityFile: "~/.ssh/id_ed25519"
        )

        let args = SSHForwarder.tcpFallbackArguments(host: host, localPort: 50123, remotePort: 51234)

        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertFalse(args.contains("StreamLocalBindMask=0177"))
        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("~/.ssh/id_ed25519"))
        XCTAssertTrue(args.contains("-R"))
        XCTAssertTrue(args.contains("127.0.0.1:51234:127.0.0.1:50123"))
        XCTAssertEqual(args.last, "alice@example.com")
    }

    func testTCPFallbackArgumentsIncludePerHostExtraSSHArgumentsBeforeRemoteSpec() throws {
        let host = RemoteHost(
            name: "test",
            host: "example.com",
            user: "alice",
            extraSSHArguments: ["-J", "bastion"]
        )

        let args = SSHForwarder.tcpFallbackArguments(host: host, localPort: 50123, remotePort: 51234)

        let jumpIndex = try XCTUnwrap(args.firstIndex(of: "-J"))
        let remoteSpecIndex = try XCTUnwrap(args.firstIndex(of: "-R"))
        let targetIndex = try XCTUnwrap(args.firstIndex(of: "alice@example.com"))
        XCTAssertLessThan(jumpIndex, remoteSpecIndex)
        XCTAssertLessThan(remoteSpecIndex, targetIndex)
    }

    func testTCPFallbackRemotePortCandidatesAreStableAndHighRange() {
        let host = RemoteHost(id: "host-1", name: "test", host: "example.com", user: "alice")

        let first = SSHForwarder.tcpFallbackRemotePortCandidates(host: host)
        let second = SSHForwarder.tcpFallbackRemotePortCandidates(host: host)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 5)
        XCTAssertEqual(Set(first).count, 5)
        for port in first {
            XCTAssertGreaterThanOrEqual(port, 41_000)
            XCTAssertLessThan(port, 61_000)
        }
    }

    func testTCPFallbackRemotePortCandidatesAreHostScoped() {
        let firstHost = RemoteHost(id: "host-alpha", name: "devbox a", host: "example.com", user: "alice")
        let secondHost = RemoteHost(id: "host-beta", name: "devbox b", host: "example.com", user: "alice")

        let first = SSHForwarder.tcpFallbackRemotePortCandidates(host: firstHost)
        let second = SSHForwarder.tcpFallbackRemotePortCandidates(host: secondHost)

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(Set(first).isDisjoint(with: Set(second)))
    }

    private func smokeSSHArgsBase64(_ args: [String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: args)
        return data.base64EncodedString()
    }

    func testLocalTCPUnixBridgeForwardsRequestAndResponse() throws {
        let socketPath = "/tmp/an-bridge-\(UUID().uuidString).sock"
        let serverFD = try makeUnixEchoServer(path: socketPath)
        defer {
            close(serverFD)
            unlink(socketPath)
        }

        let accepted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let clientFD = accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(clientFD, $0.baseAddress, $0.count)
            }
            if count > 0 {
                let prefix = Array("echo:".utf8)
                _ = prefix.withUnsafeBytes {
                    Darwin.write(clientFD, $0.baseAddress, $0.count)
                }
                _ = buffer.withUnsafeBytes {
                    Darwin.write(clientFD, $0.baseAddress, count)
                }
            }
            shutdown(clientFD, SHUT_RDWR)
            close(clientFD)
            accepted.signal()
        }

        let bridge = LocalTCPUnixBridge(unixSocketPath: socketPath)
        let port = try bridge.start()
        defer { bridge.stop() }

        let tcpFD = try connectTCP(port: port)
        defer { close(tcpFD) }
        let request = Array("ping".utf8)
        _ = request.withUnsafeBytes {
            Darwin.write(tcpFD, $0.baseAddress, $0.count)
        }
        shutdown(tcpFD, SHUT_WR)

        var response = [UInt8](repeating: 0, count: 64)
        let responseCount = response.withUnsafeMutableBytes {
            Darwin.read(tcpFD, $0.baseAddress, $0.count)
        }

        XCTAssertEqual(String(bytes: response.prefix(max(responseCount, 0)), encoding: .utf8), "echo:ping")
        XCTAssertEqual(accepted.wait(timeout: .now() + 2), .success)
    }

    private func makeUnixEchoServer(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        unlink(path)

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        precondition(bytes.count < MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for index in 0..<bytes.count {
                buffer[index] = bytes[index]
            }
            buffer[bytes.count] = 0
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        guard listen(fd, 1) == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }

    private func connectTCP(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }
}
