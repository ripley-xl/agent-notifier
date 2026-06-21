import Darwin
import Foundation

struct RemoteSpoolDrainResult: Sendable, Equatable {
    let fetched: Int
    let delivered: Int
    let acknowledged: Int
    let failed: Int
    let message: String
}

enum RemoteSpoolDrainer {
    private struct Record: Decodable {
        let id: String
        let wireB64: String

        private enum CodingKeys: String, CodingKey {
            case id
            case wireB64 = "wire_b64"
        }
    }

    static func drain(host: RemoteHost, limit: Int = 100) async -> RemoteSpoolDrainResult {
        let fetch = await RemoteInstaller.runSSH(
            host: host,
            command: fetchCommand(runtimeID: host.remoteRuntimeIdentifier, limit: limit),
            timeout: 15
        )
        guard fetch.ok else {
            return RemoteSpoolDrainResult(
                fetched: 0,
                delivered: 0,
                acknowledged: 0,
                failed: 0,
                message: "Spool drain failed: \(fetch.stderrSummary)"
            )
        }

        let records = parseRecords(stdout: fetch.stdout)
        guard !records.isEmpty else {
            return RemoteSpoolDrainResult(
                fetched: 0,
                delivered: 0,
                acknowledged: 0,
                failed: 0,
                message: "No spooled events"
            )
        }

        var deliveredIDs: [String] = []
        var failed = 0
        for record in records {
            guard isSafeRecordID(record.id),
                  let data = Data(base64Encoded: record.wireB64) else {
                failed += 1
                continue
            }
            do {
                let response = try await sendToLocalHookServerAsync(data: data, socketPath: HookServer.socketPath)
                if responseLooksDeliverable(response) {
                    deliveredIDs.append(record.id)
                } else {
                    failed += 1
                }
            } catch {
                failed += 1
            }
        }

        var acknowledged = 0
        if !deliveredIDs.isEmpty {
            let ack = await RemoteInstaller.runSSH(
                host: host,
                command: ackCommand(runtimeID: host.remoteRuntimeIdentifier, recordIDs: deliveredIDs),
                timeout: 10
            )
            if ack.ok {
                acknowledged = Int(ack.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                failed += max(0, deliveredIDs.count - acknowledged)
            } else {
                failed += deliveredIDs.count
            }
        }

        let message = "Drained \(acknowledged)/\(records.count) spooled events"
        return RemoteSpoolDrainResult(
            fetched: records.count,
            delivered: deliveredIDs.count,
            acknowledged: acknowledged,
            failed: failed,
            message: message
        )
    }

    static func fetchCommand(runtimeID: String, limit: Int) -> String {
        let cappedLimit = max(1, min(limit, 500))
        let py = """
import base64
import json
import os
import pathlib
import stat
import sys

runtime_id = \(pythonStringLiteral(runtimeID))
limit = \(cappedLimit)
spool_dir = pathlib.Path.home() / ".agent-notifier" / "spool" / runtime_id

if not spool_dir.exists():
    sys.exit(0)
try:
    st = spool_dir.stat()
    if st.st_uid != os.getuid() or (stat.S_IMODE(st.st_mode) & 0o077):
        sys.exit(2)
except Exception:
    sys.exit(2)

for path in sorted(spool_dir.glob("*.json"))[:limit]:
    try:
        st = path.stat()
        if st.st_uid != os.getuid() or (stat.S_IMODE(st.st_mode) & 0o077):
            continue
        record = json.loads(path.read_text(encoding="utf-8"))
        record_id = record.get("id")
        wire = record.get("wire")
        if record_id != path.stem or not isinstance(wire, dict):
            continue
        wire_bytes = json.dumps(wire, sort_keys=True, separators=(",", ":")).encode("utf-8")
        print(json.dumps({
            "id": record_id,
            "wire_b64": base64.b64encode(wire_bytes).decode("ascii"),
        }, sort_keys=True, separators=(",", ":")))
    except Exception:
        continue
"""
        return "python3 - <<'PY'\n\(py)\nPY"
    }

    static func ackCommand(runtimeID: String, recordIDs: [String]) -> String {
        let safeIDs = recordIDs.filter(isSafeRecordID)
        let idsData = (try? JSONSerialization.data(withJSONObject: safeIDs, options: [.sortedKeys])) ?? Data("[]".utf8)
        let idsB64 = idsData.base64EncodedString()
        let py = """
import base64
import json
import pathlib
import re

runtime_id = \(pythonStringLiteral(runtimeID))
ids = json.loads(base64.b64decode("\(idsB64)").decode("utf-8"))
spool_dir = pathlib.Path.home() / ".agent-notifier" / "spool" / runtime_id
pattern = re.compile(r"^[0-9]+-[0-9a-f]{32}$")
acked = 0
for record_id in ids:
    if not isinstance(record_id, str) or not pattern.match(record_id):
        continue
    path = spool_dir / (record_id + ".json")
    try:
        path.unlink()
        acked += 1
    except FileNotFoundError:
        acked += 1
    except Exception:
        pass
print(acked)
"""
        return "python3 - <<'PY'\n\(py)\nPY"
    }

    static func parseRecordLines(_ stdout: String) -> [(id: String, wireB64: String)] {
        parseRecords(stdout: stdout).map { ($0.id, $0.wireB64) }
    }

    private static func sendToLocalHookServerAsync(data: Data, socketPath: String) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try sendToLocalHookServer(data: data, socketPath: socketPath)
        }.value
    }

    private static func parseRecords(stdout: String) -> [Record] {
        let decoder = JSONDecoder()
        return stdout
            .split(separator: "\n")
            .compactMap { line -> Record? in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(Record.self, from: data)
            }
    }

    private static func sendToLocalHookServer(data: Data, socketPath: String) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxPathBytes = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxPathBytes else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for index in 0..<pathBytes.count {
                buffer[index] = pathBytes[index]
            }
            buffer[pathBytes.count] = 0
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        try writeAll(data, to: fd)
        shutdown(fd, SHUT_WR)

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            response.append(buffer, count: count)
            if response.count > 1_048_576 { break }
        }
        return response
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
                written += count
            }
        }
    }

    static func responseLooksDeliverable(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return !data.isEmpty
        }
        if raw["error"] != nil { return false }
        if let ok = raw["ok"] as? Bool, ok == false { return false }
        if raw["protocol"] as? String == "agent-notifier.remote.v2",
           let payloadB64 = raw["payload_b64"] as? String,
           let payloadData = Data(base64Encoded: payloadB64),
           let inner = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] {
            if inner["error"] != nil { return false }
            if let ok = inner["ok"] as? Bool, ok == false { return false }
        }
        return true
    }

    static func isSafeRecordID(_ value: String) -> Bool {
        guard value.count <= 80 else { return false }
        let pattern = #"^[0-9]+-[0-9a-f]{32}$"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    private static func pythonStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }
}
