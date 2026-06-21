import XCTest
@testable import AgentNotifier

final class RemoteSpoolDrainerTests: XCTestCase {
    func testRecordIDValidationAcceptsOnlyHookGeneratedIDs() {
        XCTAssertTrue(RemoteSpoolDrainer.isSafeRecordID("1718910000000-0123456789abcdef0123456789abcdef"))
        XCTAssertFalse(RemoteSpoolDrainer.isSafeRecordID("../1718910000000-0123456789abcdef0123456789abcdef"))
        XCTAssertFalse(RemoteSpoolDrainer.isSafeRecordID("1718910000000-xyz"))
        XCTAssertFalse(RemoteSpoolDrainer.isSafeRecordID(String(repeating: "1", count: 81)))
    }

    func testParseRecordLinesSkipsMalformedRows() {
        let stdout = """
        {"id":"1718910000000-0123456789abcdef0123456789abcdef","wire_b64":"eyJvayI6dHJ1ZX0="}
        not-json
        {"id":"missing-wire"}
        """

        let records = RemoteSpoolDrainer.parseRecordLines(stdout)

        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, "1718910000000-0123456789abcdef0123456789abcdef")
        XCTAssertEqual(records.first?.wireB64, "eyJvayI6dHJ1ZX0=")
    }

    func testResponseLooksDeliverableAcceptsSignedRemoteEnvelope() throws {
        let inner = #"{}"#.data(using: .utf8)!.base64EncodedString()
        let raw = #"{"protocol":"agent-notifier.remote.v2","payload_b64":"\#(inner)"}"#

        XCTAssertTrue(RemoteSpoolDrainer.responseLooksDeliverable(Data(raw.utf8)))
    }

    func testResponseLooksDeliverableRejectsSignedRemoteEnvelopeError() throws {
        let inner = #"{"ok":false,"error":"replayed_remote_envelope"}"#.data(using: .utf8)!.base64EncodedString()
        let raw = #"{"protocol":"agent-notifier.remote.v2","payload_b64":"\#(inner)"}"#

        XCTAssertFalse(RemoteSpoolDrainer.responseLooksDeliverable(Data(raw.utf8)))
    }

    func testResponseLooksDeliverableRejectsPlainError() {
        XCTAssertFalse(RemoteSpoolDrainer.responseLooksDeliverable(Data(#"{"ok":false,"error":"bad"}"#.utf8)))
    }

    func testFetchCommandReadsHostScopedPrivateSpoolDirectory() {
        let command = RemoteSpoolDrainer.fetchCommand(runtimeID: "host-1", limit: 999)

        XCTAssertTrue(command.contains(#"spool_dir = pathlib.Path.home() / ".agent-notifier" / "spool" / runtime_id"#))
        XCTAssertTrue(command.contains(#"runtime_id = "host-1""#))
        XCTAssertTrue(command.contains("limit = 500"))
        XCTAssertTrue(command.contains("stat.S_IMODE(st.st_mode) & 0o077"))
        XCTAssertTrue(command.contains(#""wire_b64""#))
    }

    func testRemoteHookWritesSignedSpoolRecordWhenSocketUnavailable() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("agent-notifier-spool-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempHome) }
        let authDir = tempHome
            .appendingPathComponent(".agent-notifier")
            .appendingPathComponent("hosts")
            .appendingPathComponent("host-1")
        try fm.createDirectory(at: authDir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: authDir.path)
        let authPath = authDir.appendingPathComponent("auth.json")
        let auth = #"{"host_id":"host-1","secret":"remote-secret","version":1}"#
        try auth.write(to: authPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authPath.path)

        let hookPath = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Sources/CodeIsland/Resources/codeisland-remote-hook.py")
        let payload = #"{"hook_event_name":"SessionStart","session_id":"sess-1","cwd":"/tmp/project"}"#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [hookPath.path]
        process.environment = [
            "HOME": tempHome.path,
            "CODEISLAND_REMOTE_HOST_ID": "host-1",
            "CODEISLAND_REMOTE_HOST_NAME": "devbox",
            "CODEISLAND_SOURCE": "claude",
            "CODEISLAND_SOCKET_PATH": "/tmp/agent-notifier-missing-\(UUID().uuidString).sock",
        ]

        let stdin = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = Pipe()
        process.standardError = stderr

        try process.run()
        stdin.fileHandleForWriting.write(Data(payload.utf8))
        try stdin.fileHandleForWriting.close()
        process.waitUntilExit()

        let errorOutput = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, errorOutput)

        let spoolDir = tempHome
            .appendingPathComponent(".agent-notifier")
            .appendingPathComponent("spool")
            .appendingPathComponent("host-1")
        let files = try fm.contentsOfDirectory(at: spoolDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        let mode = try XCTUnwrap(try fm.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? NSNumber).intValue
        XCTAssertEqual(mode & 0o077, 0)

        let recordData = try Data(contentsOf: files[0])
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: recordData) as? [String: Any])
        XCTAssertEqual(record["version"] as? Int, 1)
        XCTAssertEqual(record["host_id"] as? String, "host-1")
        XCTAssertEqual(record["event"] as? String, "SessionStart")

        let wire = try XCTUnwrap(record["wire"] as? [String: Any])
        XCTAssertEqual(wire["protocol"] as? String, "agent-notifier.remote.v2")
        let authWire = try XCTUnwrap(wire["auth"] as? [String: Any])
        XCTAssertEqual(authWire["host_id"] as? String, "host-1")
        XCTAssertEqual(authWire["direction"] as? String, "request")

        let payloadB64 = try XCTUnwrap(wire["payload_b64"] as? String)
        let decodedPayload = try XCTUnwrap(Data(base64Encoded: payloadB64))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: decodedPayload) as? [String: Any])
        XCTAssertEqual(decoded["session_id"] as? String, "sess-1")
        XCTAssertEqual(decoded["_remote_host_id"] as? String, "host-1")
        XCTAssertEqual(decoded["_remote_host_name"] as? String, "devbox")
    }
}
