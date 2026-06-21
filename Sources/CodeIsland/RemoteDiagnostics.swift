import Foundation

enum RemoteTransportMode: Equatable, Sendable {
    case disconnected
    case connecting
    case liveUnixSocket(path: String)
    case liveTCPFallback(endpoint: String)
    case spool(failureMessage: String)
    case failed(String)

    var diagnosticName: String {
        switch self {
        case .disconnected:
            return "disconnected"
        case .connecting:
            return "connecting"
        case .liveUnixSocket:
            return "live_unix_socket"
        case .liveTCPFallback:
            return "live_tcp_fallback"
        case .spool:
            return "spool"
        case .failed:
            return "failed"
        }
    }

    var diagnosticDetail: String? {
        switch self {
        case .liveUnixSocket(let path):
            return path
        case .liveTCPFallback(let endpoint):
            return endpoint
        case .spool(let failureMessage):
            return failureMessage
        case .failed(let message):
            return message
        case .disconnected, .connecting:
            return nil
        }
    }
}

enum RemoteHealthStatus: Equatable, Sendable {
    case unknown
    case probing
    case healthy(String)
    case failed(String)

    var diagnosticName: String {
        switch self {
        case .unknown:
            return "unknown"
        case .probing:
            return "probing"
        case .healthy:
            return "healthy"
        case .failed:
            return "failed"
        }
    }

    var diagnosticDetail: String? {
        switch self {
        case .healthy(let message), .failed(let message):
            return message
        case .unknown, .probing:
            return nil
        }
    }
}

struct RemoteFailureAdvice: Equatable, Sendable {
    let category: String
    let likelyCause: String
    let suggestedAction: String

    static func classify(messages: [String]) -> RemoteFailureAdvice? {
        let text = messages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
            .lowercased()

        guard !text.isEmpty else { return nil }

        if containsAny(text, [
            "host key verification failed",
            "remote host identification has changed",
            "offending key",
        ]) {
            return RemoteFailureAdvice(
                category: "ssh_host_key",
                likelyCause: "The SSH host key is new, changed, or not trusted.",
                suggestedAction: "Verify the host fingerprint, then update known_hosts for this SSH alias."
            )
        }

        if containsAny(text, [
            "could not resolve hostname",
            "name or service not known",
            "nodename nor servname",
            "temporary failure in name resolution",
            "no address associated with hostname",
        ]) {
            return RemoteFailureAdvice(
                category: "ssh_dns",
                likelyCause: "The SSH hostname or alias cannot be resolved.",
                suggestedAction: "Check the host value, ~/.ssh/config alias, DNS, and VPN state."
            )
        }

        if containsAny(text, ["connection refused"]) {
            return RemoteFailureAdvice(
                category: "ssh_connection_refused",
                likelyCause: "The target host is reachable, but the SSH port refused the connection.",
                suggestedAction: "Check sshd, the configured port, firewall rules, and jump-host settings."
            )
        }

        if containsAny(text, [
            "operation timed out",
            "connection timed out",
            "network is unreachable",
            "no route to host",
        ]) {
            return RemoteFailureAdvice(
                category: "ssh_network",
                likelyCause: "The Mac cannot reach the SSH server over the network.",
                suggestedAction: "Check VPN, network routing, firewall rules, and whether the host is awake."
            )
        }

        if containsAny(text, [
            "permission denied (publickey",
            "permission denied, please try again",
            "authentication failed",
            "too many authentication failures",
            "sign_and_send_pubkey",
            "no supported authentication methods",
        ]) {
            return RemoteFailureAdvice(
                category: "ssh_auth",
                likelyCause: "SSH authentication failed before Agent Notifier could install or probe hooks.",
                suggestedAction: "Check the SSH key, IdentityFile, SSH_AUTH_SOCK, and BatchMode-compatible login."
            )
        }

        if containsAny(text, [
            "remote port forwarding failed for listen path",
            "cannot listen on path",
            "streamlocal",
            "unix listener",
        ]) {
            return RemoteFailureAdvice(
                category: "reverse_unix_socket",
                likelyCause: "Reverse Unix socket forwarding failed on the remote SSH server.",
                suggestedAction: "Check StreamLocal forwarding support and stale socket cleanup; TCP fallback should be tried next."
            )
        }

        if containsAny(text, [
            "remote port forwarding failed for listen port",
            "administratively prohibited",
            "allowtcpforwarding",
            "permitopen",
            "tcp fallback exhausted",
            "tcp fallback failed",
            "forwarding disabled",
        ]) {
            return RemoteFailureAdvice(
                category: "reverse_tcp_forwarding",
                likelyCause: "Reverse TCP forwarding is blocked or no fallback port could be bound.",
                suggestedAction: "Enable AllowTcpForwarding for this SSH account or rely on spool mode for non-blocking events."
            )
        }

        if containsAny(text, [
            "upload failed",
            "opencode plugin upload failed",
            "missing remote hook resource",
            "missing remote opencode plugin resource",
            "remote hook endpoint missing",
            "remote auth secret missing",
        ]) {
            return RemoteFailureAdvice(
                category: "remote_hook_install",
                likelyCause: "The SSH tunnel connected, but Agent Notifier could not prepare the remote hook install.",
                suggestedAction: "Check short SSH exec access, remote home directory permissions, and reconnect to reinstall hooks."
            )
        }

        if containsAny(text, [
            "health probe failed",
            "bad_health_probe",
            "host mismatch",
            "invalid json",
            "hmac",
            "signature",
        ]) {
            return RemoteFailureAdvice(
                category: "remote_health_probe",
                likelyCause: "The SSH tunnel is up, but the signed hook round trip did not validate.",
                suggestedAction: "Reconnect or reinstall hooks so the host id, endpoint, and auth.json are refreshed together."
            )
        }

        if containsAny(text, [
            "python3: command not found",
            "python: not found",
            "agent-notifier-remote-hook.py",
            "codeisland-remote-hook.py",
            "opencode-remote.js",
            "install failed",
        ]) {
            return RemoteFailureAdvice(
                category: "remote_hook_runtime",
                likelyCause: "The remote hook runtime or installed hook files are missing or stale.",
                suggestedAction: "Install Python 3 if needed, then reconnect or use Reinstall for this host."
            )
        }

        if containsAny(text, [
            "spool unavailable",
            "spool drain",
            "ack failed",
        ]) {
            return RemoteFailureAdvice(
                category: "remote_spool",
                likelyCause: "The live tunnel failed and the spool fallback could not drain cleanly.",
                suggestedAction: "Check ordinary SSH exec, remote spool directory permissions, and available disk space."
            )
        }

        if containsAny(text, ["invalid host"]) {
            return RemoteFailureAdvice(
                category: "host_config",
                likelyCause: "The remote host configuration is incomplete.",
                suggestedAction: "Set a host name or SSH config alias before connecting."
            )
        }

        if containsAny(text, [
            "gave up after",
            "connection reset by peer",
            "broken pipe",
            "ssh exited",
            "failed",
            "error",
            "unavailable",
            "missing",
        ]) {
            return RemoteFailureAdvice(
                category: "remote_unknown",
                likelyCause: "The remote SSH path failed, but the captured error is not specific enough.",
                suggestedAction: "Copy this report and run the same SSH target from Terminal to collect the full ssh error."
            )
        }

        return nil
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}

struct RemoteHostDiagnosticsSnapshot: Equatable, Sendable {
    let hostID: String
    let hostName: String
    let displayAddress: String
    let runtimeID: String
    let autoConnect: Bool
    let identityFileName: String?
    let extraSSHArgumentsCount: Int
    let authSocketConfigured: Bool
    let connectionStatus: String
    let transportMode: RemoteTransportMode
    let healthStatus: RemoteHealthStatus
    let endpoint: RemoteHookEndpoint?
    let installRunning: Bool
    let lastMessage: String?
    let remoteSecretConfigured: Bool
    let spoolDrainActive: Bool
    let healthProbeActive: Bool
    let reconnectAttempt: Int?
    let reconnectMaxAttempts: Int

    init(
        host: RemoteHost,
        connectionStatus: String,
        transportMode: RemoteTransportMode,
        healthStatus: RemoteHealthStatus,
        endpoint: RemoteHookEndpoint?,
        installRunning: Bool,
        lastMessage: String?,
        remoteSecretConfigured: Bool,
        spoolDrainActive: Bool,
        healthProbeActive: Bool,
        reconnectAttempt: Int?,
        reconnectMaxAttempts: Int
    ) {
        self.hostID = host.id
        self.hostName = host.name
        self.displayAddress = host.displayAddress
        self.runtimeID = host.remoteRuntimeIdentifier
        self.autoConnect = host.autoConnect
        self.identityFileName = Self.fileName(from: host.identityFile)
        self.extraSSHArgumentsCount = host.extraSSHArguments.count
        self.authSocketConfigured = !host.authSocket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.connectionStatus = Self.redact(connectionStatus, host: host) ?? connectionStatus
        self.transportMode = Self.redact(transportMode, host: host)
        self.healthStatus = Self.redact(healthStatus, host: host)
        self.endpoint = endpoint
        self.installRunning = installRunning
        self.lastMessage = Self.redact(lastMessage, host: host)
        self.remoteSecretConfigured = remoteSecretConfigured
        self.spoolDrainActive = spoolDrainActive
        self.healthProbeActive = healthProbeActive
        self.reconnectAttempt = reconnectAttempt
        self.reconnectMaxAttempts = reconnectMaxAttempts
    }

    func markdownReport(generatedAt: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines = [
            "# Remote SSH Diagnostics",
            "",
            "- Generated: \(formatter.string(from: generatedAt))",
            "- Host ID: \(hostID)",
            "- Host name: \(hostName)",
            "- SSH target: \(displayAddress)",
            "- Runtime ID: \(runtimeID)",
            "- Auto-connect: \(autoConnect ? "enabled" : "disabled")",
            "- Identity file: \(identityFileName.map { "configured (\($0))" } ?? "not configured")",
            "- Extra SSH options: \(extraSSHArgumentsCount > 0 ? "configured (\(extraSSHArgumentsCount) arg(s), redacted)" : "not configured")",
            "- SSH_AUTH_SOCK: \(authSocketConfigured ? "configured" : "not configured")",
            "- Connection status: \(connectionStatus)",
            "- Transport mode: \(transportMode.diagnosticName)",
            "- Health status: \(healthStatus.diagnosticName)",
        ]

        if let detail = transportMode.diagnosticDetail, !detail.isEmpty {
            lines.append("- Transport detail: \(detail)")
        }
        if let detail = healthStatus.diagnosticDetail, !detail.isEmpty {
            lines.append("- Health detail: \(detail)")
        }
        if let endpoint {
            lines.append("- Hook endpoint: \(endpoint.diagnosticDescription)")
        }
        lines += [
            "- Hook install running: \(installRunning ? "yes" : "no")",
            "- Remote secret: \(remoteSecretConfigured ? "configured (redacted)" : "not configured")",
            "- Spool drain: \(spoolDrainActive ? "active" : "inactive")",
            "- Health monitor: \(healthProbeActive ? "active" : "inactive")",
        ]
        if let reconnectAttempt {
            lines.append("- Reconnect attempt: \(reconnectAttempt)/\(reconnectMaxAttempts)")
        } else {
            lines.append("- Reconnect attempt: none")
        }
        if let lastMessage, !lastMessage.isEmpty {
            lines.append("- Last message: \(lastMessage)")
        }
        if let advice = RemoteFailureAdvice.classify(messages: diagnosticMessages) {
            lines += [
                "",
                "## Suggested next step",
                "",
                "- Failure category: \(advice.category)",
                "- Likely cause: \(advice.likelyCause)",
                "- Suggested action: \(advice.suggestedAction)",
            ]
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private var diagnosticMessages: [String] {
        var messages = [connectionStatus]
        if let detail = transportMode.diagnosticDetail {
            messages.append(detail)
        }
        if let detail = healthStatus.diagnosticDetail {
            messages.append(detail)
        }
        if let lastMessage {
            messages.append(lastMessage)
        }
        return messages
    }

    private static func fileName(from path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fileName = (trimmed as NSString).lastPathComponent
        return fileName.isEmpty ? "configured" : fileName
    }

    private static func redact(_ message: String?, host: RemoteHost) -> String? {
        guard var message, !message.isEmpty else { return message }
        let sensitivePaths = [host.identityFile, host.authSocket]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for path in sensitivePaths {
            message = message.replacingOccurrences(of: path, with: "<redacted-path>")
            let expanded = (path as NSString).expandingTildeInPath
            if expanded != path {
                message = message.replacingOccurrences(of: expanded, with: "<redacted-path>")
            }
        }
        return message
    }

    private static func redact(_ mode: RemoteTransportMode, host: RemoteHost) -> RemoteTransportMode {
        switch mode {
        case .failed(let message):
            return .failed(redact(message, host: host) ?? message)
        case .spool(let failureMessage):
            return .spool(failureMessage: redact(failureMessage, host: host) ?? failureMessage)
        case .disconnected, .connecting, .liveUnixSocket, .liveTCPFallback:
            return mode
        }
    }

    private static func redact(_ status: RemoteHealthStatus, host: RemoteHost) -> RemoteHealthStatus {
        switch status {
        case .healthy(let message):
            return .healthy(redact(message, host: host) ?? message)
        case .failed(let message):
            return .failed(redact(message, host: host) ?? message)
        case .unknown, .probing:
            return status
        }
    }
}

extension RemoteHookEndpoint {
    var diagnosticDescription: String {
        switch self {
        case .unixSocket(let path):
            return "unix_socket \(path)"
        case .tcpLoopback(let host, let port):
            return "tcp_loopback \(host):\(port)"
        }
    }
}
