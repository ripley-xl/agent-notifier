import AppKit
import Foundation
import AgentNotifierCore
import Network
import os.log

private let smokeLog = Logger(subsystem: "com.codeisland", category: "SmokeControlServer")

@MainActor
final class SmokeControlServer {
    private let appState: AppState
    private let socketPath: String
    private var listener: NWListener?

    init(appState: AppState, socketPath: String) {
        self.appState = appState
        self.socketPath = socketPath
    }

    func start() {
        unlink(socketPath)
        let previousUmask = umask(0o077)

        let params = NWParameters()
        params.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        params.requiredLocalEndpoint = NWEndpoint.unix(path: socketPath)

        do {
            listener = try NWListener(using: params)
        } catch {
            umask(previousUmask)
            smokeLog.error("Failed to create smoke control listener: \(error.localizedDescription)")
            return
        }

        listener?.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                self?.handleConnection(connection)
            }
        }

        listener?.stateUpdateHandler = { [socketPath, previousUmask] state in
            switch state {
            case .ready:
                umask(previousUmask)
                chmod(socketPath, 0o700)
                smokeLog.info("Smoke control listening on \(socketPath)")
            case .failed(let error):
                umask(previousUmask)
                smokeLog.error("Smoke control failed: \(error.localizedDescription)")
            default:
                break
            }
        }

        listener?.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        unlink(socketPath)
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        receiveAll(connection: connection, accumulated: Data())
    }

    private func receiveAll(connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return }
                var data = accumulated
                if let content {
                    data.append(content)
                }
                if isComplete || error != nil {
                    let response = await self.handleCommand(data)
                    connection.send(content: response, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                } else {
                    self.receiveAll(connection: connection, accumulated: data)
                }
            }
        }
    }

    private func handleCommand(_ data: Data) async -> Data {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = raw["command"] as? String else {
            return jsonResponse(ok: false, error: "invalid_command")
        }

        let wait = (raw["wait"] as? Bool) ?? false
        let timeoutMS = max(0, min((raw["timeout_ms"] as? Int) ?? 10_000, 240_000))

        switch command {
        case "status":
            return jsonResponse(ok: true)
        case "addRemoteHost":
            guard let hostID = nonEmptyString(raw["host_id"]),
                  let sshHost = nonEmptyString(raw["ssh_host"]) else {
                return jsonResponse(ok: false, error: "missing_remote_host")
            }
            if RemoteManager.shared.host(id: hostID) != nil {
                RemoteManager.shared.removeHost(id: hostID)
            }
            let port = raw["port"] as? Int
            let host = RemoteHost(
                id: hostID,
                name: nonEmptyString(raw["name"]) ?? hostID,
                host: sshHost,
                user: (raw["user"] as? String) ?? "",
                port: port,
                identityFile: (raw["identity_file"] as? String) ?? "",
                extraSSHArguments: (raw["extra_ssh_args"] as? [String]) ?? [],
                autoConnect: (raw["auto_connect"] as? Bool) ?? false,
                authSocket: (raw["auth_socket"] as? String) ?? ""
            )
            RemoteManager.shared.addHost(host)
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "clearSmokeRemoteHosts":
            for host in RemoteManager.shared.hosts where host.id.hasPrefix("manager-smoke-") {
                RemoteManager.shared.removeHost(id: host.id)
            }
            return jsonResponse(ok: true, fields: remoteHostCountFields())
        case "connectRemoteHost":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            guard RemoteManager.shared.host(id: hostID) != nil else {
                return jsonResponse(ok: false, error: "remote_host_not_found")
            }
            RemoteManager.shared.connect(id: hostID)
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "disconnectRemoteHost":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            RemoteManager.shared.disconnect(id: hostID)
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "removeRemoteHost":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            RemoteManager.shared.removeHost(id: hostID)
            var fields = remoteHostCountFields()
            fields["remote_host_id"] = hostID
            return jsonResponse(ok: true, fields: fields)
        case "triggerRemoteWake":
            RemoteManager.shared.handleSystemWake()
            return jsonResponse(ok: true)
        case "dropRemoteTunnel":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            guard RemoteManager.shared.host(id: hostID) != nil else {
                return jsonResponse(ok: false, error: "remote_host_not_found")
            }
            guard RemoteManager.shared.dropTunnelForSmoke(id: hostID) else {
                return jsonResponse(ok: false, error: "remote_tunnel_not_running", fields: smokeRemoteHostFields(hostID: hostID))
            }
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "waitRemoteHealthy":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            let failFast = (raw["allow_failed"] as? Bool) != true
            guard await waitForRemoteHealthy(hostID: hostID, timeoutMS: timeoutMS, failFast: failFast) else {
                return jsonResponse(ok: false, error: "remote_health_timeout", fields: smokeRemoteHostFields(hostID: hostID))
            }
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "waitRemoteUnhealthy":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            guard await waitForRemoteUnhealthy(hostID: hostID, timeoutMS: timeoutMS) else {
                return jsonResponse(ok: false, error: "remote_unhealthy_timeout", fields: smokeRemoteHostFields(hostID: hostID))
            }
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "remoteHostStatus":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            return jsonResponse(ok: true, fields: smokeRemoteHostFields(hostID: hostID))
        case "drainRemoteSpool":
            guard let hostID = nonEmptyString(raw["host_id"]) else {
                return jsonResponse(ok: false, error: "missing_host_id")
            }
            guard let result = await RemoteManager.shared.drainSpoolForSmoke(id: hostID) else {
                return jsonResponse(ok: false, error: "remote_host_not_found")
            }
            var fields = smokeRemoteHostFields(hostID: hostID)
            fields["spool_fetched"] = result.fetched
            fields["spool_delivered"] = result.delivered
            fields["spool_acknowledged"] = result.acknowledged
            fields["spool_failed"] = result.failed
            fields["spool_message"] = result.message
            return jsonResponse(ok: true, fields: fields)
        case "cacheRemoteSecret":
            guard let hostID = nonEmptyString(raw["host_id"]),
                  let secret = nonEmptyString(raw["secret"]) else {
                return jsonResponse(ok: false, error: "missing_remote_secret")
            }
            RemoteManager.shared.cacheRemoteSecret(secret, hostID: hostID)
            return jsonResponse(ok: true, fields: [
                "remote_host_id": hostID,
                "remote_secret_cached": true,
            ])
        case "waitSession":
            guard let sessionID = raw["session_id"] as? String, !sessionID.isEmpty else {
                return jsonResponse(ok: false, error: "missing_session_id")
            }
            let expectedRemoteHostID = raw["remote_host_id"] as? String
            guard await waitUntil(timeoutMS: timeoutMS, condition: {
                guard let session = self.smokeSession(sessionID: sessionID, remoteHostID: expectedRemoteHostID) else {
                    return false
                }
                guard let expectedRemoteHostID, !expectedRemoteHostID.isEmpty else { return true }
                return session.remoteHostId == expectedRemoteHostID
            }) else {
                return jsonResponse(ok: false, error: "session_timeout")
            }
            var fields: [String: Any] = ["requested_session_id": sessionID]
            if let match = smokeSessionMatch(sessionID: sessionID, remoteHostID: expectedRemoteHostID) {
                fields["session_id"] = match.id
                let session = match.session
                fields["session_is_remote"] = session.isRemote
                if let remoteHostId = session.remoteHostId {
                    fields["remote_host_id"] = remoteHostId
                }
                if let remoteHostName = session.remoteHostName {
                    fields["remote_host_name"] = remoteHostName
                }
            }
            return jsonResponse(ok: true, fields: fields)
        case "snapshotWindow":
            guard let path = raw["path"] as? String, !path.isEmpty else {
                return jsonResponse(ok: false, error: "missing_path")
            }
            do {
                let snapshot = try snapshotVisibleWindow(to: path)
                return jsonResponse(ok: true, fields: snapshot)
            } catch {
                return jsonResponse(ok: false, error: error.localizedDescription)
            }
        case "waitPermission":
            guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.permissionQueue.isEmpty }) else {
                return jsonResponse(ok: false, error: "permission_timeout")
            }
            return jsonResponse(ok: true)
        case "waitQuestion":
            guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.questionQueue.isEmpty }) else {
                return jsonResponse(ok: false, error: "question_timeout")
            }
            return jsonResponse(ok: true)
        case "waitNoPending":
            guard await waitUntil(timeoutMS: timeoutMS, condition: {
                self.appState.permissionQueue.isEmpty && self.appState.questionQueue.isEmpty
            }) else {
                return jsonResponse(ok: false, error: "pending_timeout")
            }
            return jsonResponse(ok: true)
        case "approvePermission":
            if wait {
                guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.permissionQueue.isEmpty }) else {
                    return jsonResponse(ok: false, error: "permission_timeout")
                }
            }
            guard !appState.permissionQueue.isEmpty else {
                return jsonResponse(ok: false, error: "no_permission")
            }
            appState.approvePermission()
            return jsonResponse(ok: true)
        case "denyPermission":
            if wait {
                guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.permissionQueue.isEmpty }) else {
                    return jsonResponse(ok: false, error: "permission_timeout")
                }
            }
            guard !appState.permissionQueue.isEmpty else {
                return jsonResponse(ok: false, error: "no_permission")
            }
            appState.denyPermission()
            return jsonResponse(ok: true)
        case "answerQuestion":
            let answer = (raw["answer"] as? String) ?? ""
            if wait {
                guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.questionQueue.isEmpty }) else {
                    return jsonResponse(ok: false, error: "question_timeout")
                }
            }
            guard !appState.questionQueue.isEmpty else {
                return jsonResponse(ok: false, error: "no_question")
            }
            if let askState = appState.questionQueue.first?.askUserQuestionState {
                appState.answerQuestionMulti(askState.items.map { (question: $0.payload.question, answer: answer) })
            } else {
                appState.answerQuestion(answer)
            }
            return jsonResponse(ok: true)
        case "skipQuestion":
            if wait {
                guard await waitUntil(timeoutMS: timeoutMS, condition: { !self.appState.questionQueue.isEmpty }) else {
                    return jsonResponse(ok: false, error: "question_timeout")
                }
            }
            guard !appState.questionQueue.isEmpty else {
                return jsonResponse(ok: false, error: "no_question")
            }
            appState.skipQuestion()
            return jsonResponse(ok: true)
        default:
            return jsonResponse(ok: false, error: "unknown_command")
        }
    }

    private func smokeSession(
        sessionID: String,
        remoteHostID: String?
    ) -> SessionSnapshot? {
        smokeSessionMatch(sessionID: sessionID, remoteHostID: remoteHostID)?.session
    }

    private func smokeSessionMatch(
        sessionID: String,
        remoteHostID: String?
    ) -> (id: String, session: SessionSnapshot)? {
        for candidate in smokeSessionIDCandidates(sessionID: sessionID, remoteHostID: remoteHostID) {
            if let session = appState.sessions[candidate] {
                return (candidate, session)
            }
        }
        return nil
    }

    private func smokeSessionIDCandidates(sessionID: String, remoteHostID: String?) -> [String] {
        var candidates = [sessionID]
        if let remoteHostID, !remoteHostID.isEmpty, !sessionID.hasPrefix("remote:") {
            let remoteSessionID = "remote:\(remoteHostID):\(sessionID)"
            if remoteSessionID != sessionID {
                candidates.append(remoteSessionID)
            }
        }
        return candidates
    }

    private func smokeRemoteHostFields(hostID: String) -> [String: Any] {
        var fields = remoteHostCountFields()
        fields.merge([
            "remote_host_id": hostID,
        ]) { _, new in new }
        guard let snapshot = RemoteManager.shared.diagnosticsSnapshot(for: hostID) else {
            fields["remote_host_found"] = false
            return fields
        }
        fields["remote_host_found"] = true
        fields["connection_status"] = snapshot.connectionStatus
        fields["transport_mode"] = snapshot.transportMode.diagnosticName
        fields["health_status"] = snapshot.healthStatus.diagnosticName
        fields["install_running"] = snapshot.installRunning
        fields["spool_drain_active"] = snapshot.spoolDrainActive
        fields["health_probe_active"] = snapshot.healthProbeActive
        fields["auto_connect"] = snapshot.autoConnect
        if let detail = snapshot.transportMode.diagnosticDetail {
            fields["transport_detail"] = detail
        }
        if let detail = snapshot.healthStatus.diagnosticDetail {
            fields["health_detail"] = detail
        }
        if let endpoint = snapshot.endpoint {
            fields["endpoint"] = endpoint.summary
        }
        if let lastMessage = snapshot.lastMessage {
            fields["last_message"] = lastMessage
        }
        return fields
    }

    private func remoteHostCountFields() -> [String: Any] {
        [
            "remote_host_count": RemoteManager.shared.hosts.count,
            "manager_smoke_host_count": RemoteManager.shared.hosts.filter { $0.id.hasPrefix("manager-smoke-") }.count,
        ]
    }

    private func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func waitForRemoteHealthy(hostID: String, timeoutMS: Int, failFast: Bool = true) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000.0)
        while Date() < deadline {
            switch RemoteManager.shared.healthStatus[hostID] {
            case .healthy:
                return true
            case .failed:
                if failFast {
                    return false
                }
            default:
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if case .healthy = RemoteManager.shared.healthStatus[hostID] {
            return true
        }
        return false
    }

    private func waitForRemoteUnhealthy(hostID: String, timeoutMS: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000.0)
        while Date() < deadline {
            if isRemoteUnhealthy(hostID: hostID) {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return isRemoteUnhealthy(hostID: hostID)
    }

    private func isRemoteUnhealthy(hostID: String) -> Bool {
        switch RemoteManager.shared.connectionStatus[hostID] {
        case .failed, .disconnected:
            return true
        default:
            break
        }
        if case .failed = RemoteManager.shared.healthStatus[hostID] {
            return true
        }
        return false
    }

    private func waitUntil(timeoutMS: Int, condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000.0)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func snapshotVisibleWindow(to path: String) throws -> [String: Any] {
        guard let window = NSApp.windows
            .filter({ $0.isVisible && $0.alphaValue > 0 && !$0.frame.isEmpty })
            .sorted(by: { ($0.frame.width * $0.frame.height) > ($1.frame.width * $1.frame.height) })
            .first,
            let contentView = window.contentView else {
            throw SmokeSnapshotError.noVisibleWindow
        }

        let bounds = contentView.bounds
        guard bounds.width >= 20, bounds.height >= 20 else {
            throw SmokeSnapshotError.windowTooSmall
        }

        let scale = max(1, Int(window.backingScaleFactor.rounded()))
        let pixelWidth = max(1, Int(bounds.width.rounded()) * scale)
        let pixelHeight = max(1, Int(bounds.height.rounded()) * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw SmokeSnapshotError.bitmapFailed
        }
        rep.size = bounds.size
        contentView.cacheDisplay(in: bounds, to: rep)

        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw SmokeSnapshotError.pngFailed
        }
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try png.write(to: url)

        let stats = snapshotStats(rep)
        return [
            "path": path,
            "width": pixelWidth,
            "height": pixelHeight,
            "png_bytes": png.count,
            "sample_count": stats.sampleCount,
            "visible_samples": stats.visibleSamples,
            "luminance_min": stats.luminanceMin,
            "luminance_max": stats.luminanceMax,
            "luminance_spread": stats.luminanceMax - stats.luminanceMin,
        ]
    }

    private func snapshotStats(_ rep: NSBitmapImageRep) -> (
        sampleCount: Int,
        visibleSamples: Int,
        luminanceMin: Double,
        luminanceMax: Double
    ) {
        let columns = min(40, max(1, rep.pixelsWide))
        let rows = min(40, max(1, rep.pixelsHigh))
        var sampleCount = 0
        var visibleSamples = 0
        var luminanceMin = 1.0
        var luminanceMax = 0.0

        for row in 0..<rows {
            for column in 0..<columns {
                let x = min(rep.pixelsWide - 1, max(0, column * rep.pixelsWide / columns))
                let y = min(rep.pixelsHigh - 1, max(0, row * rep.pixelsHigh / rows))
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                sampleCount += 1
                let alpha = Double(color.alphaComponent)
                if alpha > 0.05 {
                    visibleSamples += 1
                }
                let luminance = 0.2126 * Double(color.redComponent)
                    + 0.7152 * Double(color.greenComponent)
                    + 0.0722 * Double(color.blueComponent)
                luminanceMin = min(luminanceMin, luminance)
                luminanceMax = max(luminanceMax, luminance)
            }
        }

        if sampleCount == 0 {
            luminanceMin = 0
            luminanceMax = 0
        }

        return (sampleCount, visibleSamples, luminanceMin, luminanceMax)
    }

    private func jsonResponse(ok: Bool, error: String? = nil, fields: [String: Any] = [:]) -> Data {
        var raw: [String: Any] = [
            "ok": ok,
            "permission_queue": appState.permissionQueue.count,
            "question_queue": appState.questionQueue.count,
            "session_count": appState.sessions.count,
            "surface": smokeSurfaceName(appState.surface),
        ]
        if let activeSessionId = appState.activeSessionId {
            raw["active_session_id"] = activeSessionId
        }
        if let surfaceSessionId = appState.surface.sessionId {
            raw["surface_session_id"] = surfaceSessionId
        }
        for (key, value) in fields {
            raw[key] = value
        }
        if let error {
            raw["error"] = error
        }
        return ((try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    private func smokeSurfaceName(_ surface: IslandSurface) -> String {
        switch surface {
        case .collapsed:
            return "collapsed"
        case .sessionList:
            return "sessionList"
        case .approvalCard:
            return "approvalCard"
        case .questionCard:
            return "questionCard"
        case .completionCard:
            return "completionCard"
        }
    }
}

private enum SmokeSnapshotError: LocalizedError {
    case noVisibleWindow
    case windowTooSmall
    case bitmapFailed
    case pngFailed

    var errorDescription: String? {
        switch self {
        case .noVisibleWindow:
            return "no_visible_window"
        case .windowTooSmall:
            return "window_too_small"
        case .bitmapFailed:
            return "bitmap_failed"
        case .pngFailed:
            return "png_failed"
        }
    }
}
