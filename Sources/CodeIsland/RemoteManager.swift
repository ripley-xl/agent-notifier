import Foundation
import Security

@MainActor
final class RemoteManager: ObservableObject {
    static let shared = RemoteManager()

    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var connectionStatus: [String: SSHForwarder.Status] = [:]
    @Published private(set) var transportMode: [String: RemoteTransportMode] = [:]
    @Published private(set) var healthStatus: [String: RemoteHealthStatus] = [:]
    @Published private(set) var installRunning: [String: Bool] = [:]
    @Published private(set) var lastMessage: [String: String] = [:]

    var onDisconnect: ((String) -> Void)?

    private var forwarders: [String: SSHForwarder] = [:]
    // Per-user remote socket path resolved at connect time (#193). Keyed by host id;
    // reused by installHooks so the SSH -R forward and the remote hooks agree.
    private var remoteSocketPaths: [String: String] = [:]
    private var remoteHookEndpoints: [String: RemoteHookEndpoint] = [:]
    private var remoteSecrets: [String: String] = [:]
    private var spoolDrainTasks: [String: Task<Void, Never>] = [:]
    private var periodicHealthProbeTasks: [String: Task<Void, Never>] = [:]
    private var periodicHealthProbeGenerations: [String: UInt64] = [:]
    private let defaults = UserDefaults.standard
    private let hostsKey = "remoteHosts"

    // Auto-reconnect (#92): when an ssh tunnel drops without the user asking for
    // it (laptop sleep / network blip / server bounce), schedule a retry with
    // exponential backoff instead of leaving the host silently disconnected.
    private var reconnectTasks: [String: Task<Void, Never>] = [:]
    private var reconnectAttempts: [String: Int] = [:]

    private static let reconnectBackoffSeconds: [Int] = [5, 15, 45, 120, 300]
    private static let reconnectMaxAttempts = 10
    nonisolated private static let periodicHealthProbeIntervalSeconds = 60
    nonisolated private static let periodicHealthProbeFailureThreshold = 2

    /// Delay (seconds) before the nth reconnect attempt (1-based). Clamped to the
    /// last entry for attempts beyond the table.
    static func reconnectDelay(attempt: Int) -> Int {
        guard attempt >= 1 else { return reconnectBackoffSeconds[0] }
        let idx = min(attempt - 1, reconnectBackoffSeconds.count - 1)
        return reconnectBackoffSeconds[idx]
    }

    static func shouldReconnectAfterWake(autoConnect: Bool, status _: SSHForwarder.Status?) -> Bool {
        autoConnect
    }

    static func shouldReconnectAfterNetworkBecameReachable(autoConnect: Bool, status: SSHForwarder.Status?) -> Bool {
        guard autoConnect else { return false }
        switch status {
        case .connected:
            return false
        case .none, .connecting, .disconnected, .failed:
            return true
        }
    }

    static func shouldFailAfterPeriodicHealthProbe(consecutiveFailures: Int, threshold: Int = periodicHealthProbeFailureThreshold) -> Bool {
        consecutiveFailures >= max(1, threshold)
    }

    static func periodicHealthProbeFailureMessage(
        _ result: RemoteHealthProbeResult,
        consecutiveFailures: Int,
        threshold: Int = periodicHealthProbeFailureThreshold
    ) -> String {
        let safeThreshold = max(1, threshold)
        return "Health probe failed \(consecutiveFailures)/\(safeThreshold): \(result.message)"
    }

    private init() {
        load()
    }

    func startup() {
        for host in hosts where host.autoConnect {
            connect(id: host.id)
        }
    }

    func handleSystemWake() {
        let reconnectHostIDs = hosts
            .filter { Self.shouldReconnectAfterWake(autoConnect: $0.autoConnect, status: connectionStatus[$0.id]) }
            .map(\.id)
        for hostID in reconnectHostIDs {
            reconnect(id: hostID)
        }
    }

    func handleNetworkBecameReachable() {
        let reconnectHostIDs = hosts
            .filter { Self.shouldReconnectAfterNetworkBecameReachable(autoConnect: $0.autoConnect, status: connectionStatus[$0.id]) }
            .map(\.id)
        for hostID in reconnectHostIDs {
            reconnect(id: hostID)
        }
    }

    func shutdown() {
        for host in hosts {
            disconnect(id: host.id)
        }
    }

    func addHost(_ host: RemoteHost) {
        hosts.append(host)
        save()
    }

    func host(id: String) -> RemoteHost? {
        hosts.first { $0.id == id }
    }

    func updateHost(_ host: RemoteHost) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        let wasConnected = (connectionStatus[host.id] == .connected)
        hosts[index] = host
        save()
        if wasConnected {
            reconnect(id: host.id)
        }
    }

    func removeHost(id: String) {
        disconnect(id: id)
        hosts.removeAll { $0.id == id }
        connectionStatus[id] = .disconnected
        transportMode[id] = .disconnected
        healthStatus[id] = .unknown
        installRunning[id] = false
        lastMessage[id] = nil
        remoteSecrets[id] = nil
        Self.deleteRemoteSecretFromKeychain(hostID: id)
        save()
    }

    func reconnect(id: String) {
        disconnect(id: id)
        connect(id: id)
    }

    func connect(id: String) {
        // User-initiated connect (or autoConnect at startup): clear any pending
        // reconnect countdown and reset the backoff attempt counter.
        cancelScheduledReconnect(id: id)
        reconnectAttempts[id] = nil
        stopPeriodicHealthProbe(id: id)
        connectInternal(id: id)
    }

    private func connectInternal(id: String) {
        guard let host = hosts.first(where: { $0.id == id }) else { return }
        guard !host.sshTarget.isEmpty else {
            connectionStatus[id] = .failed("invalid host")
            transportMode[id] = .failed("invalid host")
            healthStatus[id] = .failed("invalid host")
            lastMessage[id] = "invalid host"
            return
        }

        let forwarder = forwarders[id] ?? SSHForwarder()
        forwarders[id] = forwarder
        forwarder.onStatusChange = { [weak self] status in
            Task { @MainActor in
                self?.handleStatusChange(status, for: host)
            }
        }

        connectionStatus[id] = .connecting
        transportMode[id] = .connecting
        healthStatus[id] = .probing
        lastMessage[id] = host.displayAddress
        if remoteSecrets[id] == nil {
            remoteSecrets[id] = Self.loadRemoteSecretFromKeychain(hostID: id)
        }
        if remoteSecrets[id] == nil {
            let secret = Self.makeRemoteSecret()
            remoteSecrets[id] = secret
            _ = Self.saveRemoteSecretToKeychain(secret, hostID: id)
        }

        Task {
            let preparation = await RemoteInstaller.prepareRemoteSocketPath(host: host)
            await MainActor.run {
                guard case .connecting? = self.connectionStatus[host.id] else { return }
                guard preparation.ok, let remoteSocketPath = preparation.socketPath else {
                    self.remoteSocketPaths[host.id] = nil
                    self.handleStatusChange(.failed(preparation.message), for: host)
                    return
                }
                self.remoteSocketPaths[host.id] = remoteSocketPath
                self.remoteHookEndpoints[host.id] = .unixSocket(path: remoteSocketPath)
                forwarder.connect(host: host, localSocketPath: HookServer.socketPath, remoteSocketPath: remoteSocketPath)
            }
        }
    }

    func disconnect(id: String) {
        cancelScheduledReconnect(id: id)
        reconnectAttempts[id] = nil
        forwarders[id]?.onStatusChange = nil
        forwarders[id]?.disconnect()
        forwarders[id] = nil
        remoteSocketPaths[id] = nil
        remoteHookEndpoints[id] = nil
        stopSpoolDrain(id: id)
        stopPeriodicHealthProbe(id: id)
        connectionStatus[id] = .disconnected
        transportMode[id] = .disconnected
        healthStatus[id] = .unknown
        installRunning[id] = false
        onDisconnect?(id)
    }

    @discardableResult
    func dropTunnelForSmoke(id: String) -> Bool {
        forwarders[id]?.terminateTunnelProcessForSmoke() ?? false
    }

    private func handleStatusChange(_ status: SSHForwarder.Status, for host: RemoteHost) {
        connectionStatus[host.id] = status

        switch status {
        case .connected:
            // Tunnel is up again — forget previous failure counter.
            reconnectAttempts[host.id] = nil
            cancelScheduledReconnect(id: host.id)
            stopSpoolDrain(id: host.id)
            stopPeriodicHealthProbe(id: host.id)
            if let endpoint = forwarders[host.id]?.remoteEndpoint {
                remoteHookEndpoints[host.id] = endpoint
                transportMode[host.id] = Self.transportMode(for: endpoint)
                healthStatus[host.id] = .probing
                lastMessage[host.id] = endpoint.tcpEndpoint == nil
                    ? host.displayAddress
                    : "Live via TCP fallback \(endpoint.summary)"
            }
            Task { await installHooks(for: host) }
        case .failed(let message):
            stopPeriodicHealthProbe(id: host.id)
            installRunning[host.id] = false
            transportMode[host.id] = .failed(message)
            healthStatus[host.id] = .failed(message)
            lastMessage[host.id] = message
            onDisconnect?(host.id)
            Task { await enableSpoolMode(for: host, failureMessage: message) }
            scheduleReconnect(for: host)
        case .disconnected:
            // User-initiated disconnects go through disconnect(id:) which already
            // cleared reconnect state before we get here.
            stopPeriodicHealthProbe(id: host.id)
            installRunning[host.id] = false
            transportMode[host.id] = .disconnected
            healthStatus[host.id] = .unknown
            onDisconnect?(host.id)
        case .connecting:
            stopPeriodicHealthProbe(id: host.id)
            transportMode[host.id] = .connecting
            healthStatus[host.id] = .probing
            break
        }
    }

    private func scheduleReconnect(for host: RemoteHost) {
        // Only auto-reconnect hosts the user opted into; otherwise a failing
        // manually-triggered connect would keep retrying forever.
        guard host.autoConnect else { return }

        cancelScheduledReconnect(id: host.id)
        let nextAttempt = (reconnectAttempts[host.id] ?? 0) + 1
        guard nextAttempt <= Self.reconnectMaxAttempts else {
            lastMessage[host.id] = "Gave up after \(Self.reconnectMaxAttempts) reconnect attempts"
            return
        }
        reconnectAttempts[host.id] = nextAttempt
        let delay = Self.reconnectDelay(attempt: nextAttempt)
        lastMessage[host.id] = "Reconnecting in \(delay)s (attempt \(nextAttempt)/\(Self.reconnectMaxAttempts))"

        let hostId = host.id
        reconnectTasks[hostId] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                // Task may have been cancelled after the sleep; double-check.
                guard self.reconnectTasks[hostId] != nil else { return }
                self.reconnectTasks[hostId] = nil
                self.connectInternal(id: hostId)
            }
        }
    }

    private func cancelScheduledReconnect(id: String) {
        reconnectTasks[id]?.cancel()
        reconnectTasks[id] = nil
    }

    private func installHooks(for host: RemoteHost) async {
        installRunning[host.id] = true
        guard let remoteEndpoint = remoteHookEndpoints[host.id] else {
            installRunning[host.id] = false
            let message = "Remote hook endpoint missing"
            failConnectedRemoteSetup(host: host, message: message)
            return
        }
        guard let remoteSecret = remoteSecrets[host.id] else {
            installRunning[host.id] = false
            let message = "Remote auth secret missing"
            failConnectedRemoteSetup(host: host, message: message)
            return
        }
        let result = await RemoteInstaller.installAll(host: host, remoteEndpoint: remoteEndpoint, remoteSecret: remoteSecret)
        installRunning[host.id] = false
        lastMessage[host.id] = result.message
        if !result.ok {
            failConnectedRemoteSetup(host: host, message: result.message)
            return
        }

        healthStatus[host.id] = .probing
        let health = await RemoteInstaller.runHealthProbe(host: host, remoteEndpoint: remoteEndpoint)
        guard health.ok else {
            let message = "Health probe failed: \(health.message)"
            forwarders[host.id]?.onStatusChange = nil
            forwarders[host.id]?.disconnect()
            forwarders[host.id] = nil
            handleStatusChange(.failed(message), for: host)
            return
        }
        healthStatus[host.id] = .healthy(health.message)
        startPeriodicHealthProbe(for: host, endpoint: remoteEndpoint)

        let drainResult = await RemoteSpoolDrainer.drain(host: host)
        if drainResult.fetched > 0 || drainResult.failed > 0 {
            lastMessage[host.id] = "\(result.message) · \(drainResult.message)"
        } else {
            lastMessage[host.id] = "\(result.message) · Health ok"
        }
    }

    private func failConnectedRemoteSetup(host: RemoteHost, message: String) {
        forwarders[host.id]?.onStatusChange = nil
        forwarders[host.id]?.disconnect()
        forwarders[host.id] = nil
        handleStatusChange(.failed(message), for: host)
    }

    private func enableSpoolMode(for host: RemoteHost, failureMessage: String) async {
        guard let remoteSecret = remoteSecrets[host.id] else {
            return
        }
        let remoteEndpoint = Self.spoolInstallEndpoint(
            for: host,
            cachedEndpoint: remoteHookEndpoints[host.id]
        )
        remoteHookEndpoints[host.id] = remoteEndpoint
        guard case .failed = connectionStatus[host.id] else { return }

        installRunning[host.id] = true
        let install = await RemoteInstaller.installAll(host: host, remoteEndpoint: remoteEndpoint, remoteSecret: remoteSecret)
        installRunning[host.id] = false
        guard case .failed = connectionStatus[host.id] else { return }

        guard install.ok else {
            lastMessage[host.id] = "\(failureMessage) · Spool unavailable: \(install.message)"
            return
        }

        startSpoolDrain(for: host)
        let drainResult = await RemoteSpoolDrainer.drain(host: host)
        transportMode[host.id] = .spool(failureMessage: failureMessage)
        healthStatus[host.id] = .failed(failureMessage)
        lastMessage[host.id] = "Spool mode active · \(drainResult.message)"
    }

    func drainSpoolForSmoke(id: String) async -> RemoteSpoolDrainResult? {
        guard let host = host(id: id) else { return nil }
        let result = await RemoteSpoolDrainer.drain(host: host)
        if result.fetched > 0 || result.failed > 0 {
            lastMessage[id] = "Spool mode active · \(result.message)"
        }
        return result
    }

    private func startSpoolDrain(for host: RemoteHost) {
        guard spoolDrainTasks[host.id] == nil else { return }
        let hostID = host.id
        spoolDrainTasks[hostID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                let result = await RemoteSpoolDrainer.drain(host: host)
                await MainActor.run {
                    guard let self else { return }
                    guard self.spoolDrainTasks[hostID] != nil else { return }
                    if result.fetched > 0 || result.failed > 0 {
                        self.lastMessage[hostID] = "Spool mode active · \(result.message)"
                    }
                }
            }
        }
    }

    private func stopSpoolDrain(id: String) {
        spoolDrainTasks[id]?.cancel()
        spoolDrainTasks[id] = nil
    }

    private func startPeriodicHealthProbe(for host: RemoteHost, endpoint: RemoteHookEndpoint) {
        stopPeriodicHealthProbe(id: host.id)

        let hostID = host.id
        let generation = nextPeriodicHealthProbeGeneration(for: hostID)
        periodicHealthProbeTasks[hostID] = Task { [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.periodicHealthProbeIntervalSeconds))
                guard !Task.isCancelled else { return }

                let result = await RemoteInstaller.runHealthProbe(host: host, remoteEndpoint: endpoint)
                if result.ok {
                    let recovered = consecutiveFailures > 0
                    consecutiveFailures = 0
                    await MainActor.run {
                        guard let self else { return }
                        guard self.isCurrentPeriodicHealthProbe(hostID: hostID, endpoint: endpoint, generation: generation) else { return }
                        self.healthStatus[hostID] = .healthy(result.message)
                        if recovered {
                            self.lastMessage[hostID] = "Remote health recovered · \(result.message)"
                        }
                    }
                    continue
                }

                consecutiveFailures += 1
                let message = Self.periodicHealthProbeFailureMessage(
                    result,
                    consecutiveFailures: consecutiveFailures
                )
                let shouldFail = Self.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: consecutiveFailures)

                await MainActor.run {
                    guard let self else { return }
                    guard self.isCurrentPeriodicHealthProbe(hostID: hostID, endpoint: endpoint, generation: generation) else { return }
                    if shouldFail {
                        self.failConnectedHostAfterPeriodicHealthProbe(host: host, message: message)
                    } else {
                        self.healthStatus[hostID] = .failed(message)
                        self.lastMessage[hostID] = message
                    }
                }
            }
        }
    }

    private func stopPeriodicHealthProbe(id: String) {
        periodicHealthProbeTasks[id]?.cancel()
        periodicHealthProbeTasks[id] = nil
        _ = nextPeriodicHealthProbeGeneration(for: id)
    }

    private func nextPeriodicHealthProbeGeneration(for hostID: String) -> UInt64 {
        let next = (periodicHealthProbeGenerations[hostID] ?? 0) &+ 1
        periodicHealthProbeGenerations[hostID] = next
        return next
    }

    private func isCurrentPeriodicHealthProbe(hostID: String, endpoint: RemoteHookEndpoint, generation: UInt64) -> Bool {
        guard periodicHealthProbeGenerations[hostID] == generation else { return false }
        guard periodicHealthProbeTasks[hostID] != nil else { return false }
        guard connectionStatus[hostID] == .connected else { return false }
        return remoteHookEndpoints[hostID] == endpoint
    }

    private func failConnectedHostAfterPeriodicHealthProbe(host: RemoteHost, message: String) {
        stopPeriodicHealthProbe(id: host.id)
        forwarders[host.id]?.onStatusChange = nil
        forwarders[host.id]?.disconnect()
        forwarders[host.id] = nil
        handleStatusChange(.failed(message), for: host)
    }

    func remoteSecret(for hostID: String) -> String? {
        if let cached = remoteSecrets[hostID] {
            return cached
        }
        guard let loaded = Self.loadRemoteSecretFromKeychain(hostID: hostID) else {
            return nil
        }
        remoteSecrets[hostID] = loaded
        return loaded
    }

    func cachedRemoteSecret(for hostID: String) -> String? {
        remoteSecrets[hostID]
    }

    func cacheRemoteSecret(_ secret: String, hostID: String) {
        guard !hostID.isEmpty, !secret.isEmpty else { return }
        remoteSecrets[hostID] = secret
    }

    func diagnosticsSnapshot(for hostID: String) -> RemoteHostDiagnosticsSnapshot? {
        guard let host = host(id: hostID) else { return nil }
        return RemoteHostDiagnosticsSnapshot(
            host: host,
            connectionStatus: Self.statusDescription(connectionStatus[hostID] ?? .disconnected),
            transportMode: transportMode[hostID] ?? .disconnected,
            healthStatus: healthStatus[hostID] ?? .unknown,
            endpoint: remoteHookEndpoints[hostID],
            installRunning: installRunning[hostID] ?? false,
            lastMessage: lastMessage[hostID],
            remoteSecretConfigured: remoteSecret(for: hostID) != nil,
            spoolDrainActive: spoolDrainTasks[hostID] != nil,
            healthProbeActive: periodicHealthProbeTasks[hostID] != nil,
            reconnectAttempt: reconnectAttempts[hostID],
            reconnectMaxAttempts: Self.reconnectMaxAttempts
        )
    }

    func diagnosticsReport(for hostID: String, generatedAt: Date = Date()) -> String {
        diagnosticsSnapshot(for: hostID)?.markdownReport(generatedAt: generatedAt)
            ?? "# Remote SSH Diagnostics\n\nHost not found: \(hostID)\n"
    }

    private static func transportMode(for endpoint: RemoteHookEndpoint) -> RemoteTransportMode {
        switch endpoint {
        case .unixSocket(let path):
            return .liveUnixSocket(path: path)
        case .tcpLoopback(let host, let port):
            return .liveTCPFallback(endpoint: "\(host):\(port)")
        }
    }

    static func spoolInstallEndpoint(for host: RemoteHost, cachedEndpoint: RemoteHookEndpoint?) -> RemoteHookEndpoint {
        cachedEndpoint ?? .unixSocket(path: host.remoteSocketPath)
    }

    private static func statusDescription(_ status: SSHForwarder.Status) -> String {
        switch status {
        case .disconnected:
            return "disconnected"
        case .connecting:
            return "connecting"
        case .connected:
            return "connected"
        case .failed(let message):
            return "failed: \(message)"
        }
    }

    private static func makeRemoteSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    static func remoteSecretKeychainAccount(hostID: String) -> String {
        "remote-host:\(hostID)"
    }

    static func loadRemoteSecretFromKeychain(hostID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: remoteSecretKeychainService,
            kSecAttrAccount as String: remoteSecretKeychainAccount(hostID: hostID),
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let secret = String(data: data, encoding: .utf8),
              !secret.isEmpty else {
            return nil
        }
        return secret
    }

    @discardableResult
    static func saveRemoteSecretToKeychain(_ secret: String, hostID: String) -> Bool {
        let account = remoteSecretKeychainAccount(hostID: hostID)
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: remoteSecretKeychainService,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: remoteSecretKeychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func deleteRemoteSecretFromKeychain(hostID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: remoteSecretKeychainService,
            kSecAttrAccount as String: remoteSecretKeychainAccount(hostID: hostID),
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static let remoteSecretKeychainService = "com.agentnotifier.remote-secret"

    private func load() {
        guard let data = defaults.data(forKey: hostsKey),
              let decoded = try? JSONDecoder().decode([RemoteHost].self, from: data) else {
            hosts = []
            return
        }
        hosts = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: hostsKey)
    }
}
