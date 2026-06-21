import XCTest
@testable import AgentNotifier

@MainActor
final class RemoteManagerTests: XCTestCase {
    func testReconnectDelayFollowsExpectedBackoff() {
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 1), 5)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 2), 15)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 3), 45)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 4), 120)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 5), 300)
    }

    func testReconnectDelayClampsBeyondTable() {
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 6), 300)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 100), 300)
    }

    func testReconnectDelayNeverReturnsLessThanFirstStepForBogusInput() {
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: 0), 5)
        XCTAssertEqual(RemoteManager.reconnectDelay(attempt: -1), 5)
    }

    func testWakeRecoveryOnlyTargetsAutoConnectHosts() {
        XCTAssertFalse(RemoteManager.shouldReconnectAfterWake(autoConnect: false, status: nil))
        XCTAssertFalse(RemoteManager.shouldReconnectAfterWake(autoConnect: false, status: .connected))
        XCTAssertFalse(RemoteManager.shouldReconnectAfterWake(autoConnect: false, status: .failed("network down")))

        XCTAssertTrue(RemoteManager.shouldReconnectAfterWake(autoConnect: true, status: nil))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterWake(autoConnect: true, status: .disconnected))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterWake(autoConnect: true, status: .connecting))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterWake(autoConnect: true, status: .connected))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterWake(autoConnect: true, status: .failed("network down")))
    }

    func testNetworkReachableRecoverySkipsHealthyConnectedHosts() {
        XCTAssertFalse(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: false, status: nil))
        XCTAssertFalse(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: false, status: .failed("network down")))

        XCTAssertTrue(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: true, status: nil))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: true, status: .disconnected))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: true, status: .connecting))
        XCTAssertTrue(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: true, status: .failed("network down")))
        XCTAssertFalse(RemoteManager.shouldReconnectAfterNetworkBecameReachable(autoConnect: true, status: .connected))
    }

    func testPeriodicHealthProbeRequiresConsecutiveFailuresBeforeFailingHost() {
        XCTAssertFalse(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 0))
        XCTAssertFalse(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 1))
        XCTAssertTrue(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 2))
        XCTAssertTrue(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 3))
    }

    func testPeriodicHealthProbeThresholdIsFailClosedForBogusInput() {
        XCTAssertFalse(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 0, threshold: 0))
        XCTAssertTrue(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 1, threshold: 0))
        XCTAssertTrue(RemoteManager.shouldFailAfterPeriodicHealthProbe(consecutiveFailures: 1, threshold: -10))
    }

    func testPeriodicHealthProbeFailureMessageIncludesAttemptBudget() {
        let result = RemoteHealthProbeResult(ok: false, message: "socket unavailable", hostID: nil)

        XCTAssertEqual(
            RemoteManager.periodicHealthProbeFailureMessage(result, consecutiveFailures: 1),
            "Health probe failed 1/2: socket unavailable"
        )
    }

    func testSpoolInstallEndpointUsesCachedLiveEndpoint() {
        let host = RemoteHost(id: "host-1", name: "devbox", host: "example.com")
        let cached = RemoteHookEndpoint.tcpLoopback(host: "127.0.0.1", port: 45123)

        XCTAssertEqual(RemoteManager.spoolInstallEndpoint(for: host, cachedEndpoint: cached), cached)
    }

    func testSpoolInstallEndpointFallsBackToHostScopedSocketWhenNoLiveEndpointExists() {
        let host = RemoteHost(id: "team/dev box", name: "devbox", host: "example.com")
        let endpoint = RemoteManager.spoolInstallEndpoint(for: host, cachedEndpoint: nil)

        XCTAssertEqual(endpoint, .unixSocket(path: "/tmp/agent-notifier-team-dev-box/events.sock"))
    }

    func testRemoteSecretKeychainRoundTripIsHostScoped() {
        let firstHost = "test-\(UUID().uuidString)"
        let secondHost = "test-\(UUID().uuidString)"
        defer {
            RemoteManager.deleteRemoteSecretFromKeychain(hostID: firstHost)
            RemoteManager.deleteRemoteSecretFromKeychain(hostID: secondHost)
        }
        RemoteManager.deleteRemoteSecretFromKeychain(hostID: firstHost)
        RemoteManager.deleteRemoteSecretFromKeychain(hostID: secondHost)

        XCTAssertTrue(RemoteManager.saveRemoteSecretToKeychain("secret-one", hostID: firstHost))
        XCTAssertTrue(RemoteManager.saveRemoteSecretToKeychain("secret-two", hostID: secondHost))
        XCTAssertEqual(RemoteManager.loadRemoteSecretFromKeychain(hostID: firstHost), "secret-one")
        XCTAssertEqual(RemoteManager.loadRemoteSecretFromKeychain(hostID: secondHost), "secret-two")

        XCTAssertTrue(RemoteManager.saveRemoteSecretToKeychain("secret-one-updated", hostID: firstHost))
        XCTAssertEqual(RemoteManager.loadRemoteSecretFromKeychain(hostID: firstHost), "secret-one-updated")
        XCTAssertEqual(RemoteManager.loadRemoteSecretFromKeychain(hostID: secondHost), "secret-two")

        RemoteManager.deleteRemoteSecretFromKeychain(hostID: firstHost)
        XCTAssertNil(RemoteManager.loadRemoteSecretFromKeychain(hostID: firstHost))
        XCTAssertEqual(RemoteManager.loadRemoteSecretFromKeychain(hostID: secondHost), "secret-two")
    }

    func testCachedRemoteSecretDoesNotImplicitlyReadKeychain() {
        let hostID = "cache-\(UUID().uuidString)"
        defer {
            RemoteManager.deleteRemoteSecretFromKeychain(hostID: hostID)
        }
        RemoteManager.deleteRemoteSecretFromKeychain(hostID: hostID)
        XCTAssertTrue(RemoteManager.saveRemoteSecretToKeychain("keychain-secret", hostID: hostID))

        XCTAssertNil(RemoteManager.shared.cachedRemoteSecret(for: hostID))
        XCTAssertEqual(RemoteManager.shared.remoteSecret(for: hostID), "keychain-secret")
        XCTAssertEqual(RemoteManager.shared.cachedRemoteSecret(for: hostID), "keychain-secret")
    }

    func testRemoteEnvelopeRoutingUsesCachedSecretOnly() throws {
        let hostID = "routing-\(UUID().uuidString)"
        defer {
            RemoteManager.deleteRemoteSecretFromKeychain(hostID: hostID)
        }
        RemoteManager.deleteRemoteSecretFromKeychain(hostID: hostID)
        XCTAssertTrue(RemoteManager.saveRemoteSecretToKeychain("keychain-secret", hostID: hostID))

        let payload = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "session_id": "sess-1",
            "_remote_host_id": hostID,
        ])
        let envelope = HookServer.makeRemoteEnvelope(
            payload: payload,
            secret: "keychain-secret",
            hostID: hostID,
            timestampMS: String(Int(Date().timeIntervalSince1970 * 1000)),
            nonce: "nonce-before-cache"
        )

        let missing = HookServer.decodeRemoteEnvelope(data: envelope) { hostID in
            RemoteManager.shared.cachedRemoteSecret(for: hostID)
        }
        guard case .rejected(let missingReason) = missing else {
            XCTFail("Expected remote envelope to require an in-memory secret")
            return
        }
        XCTAssertEqual(missingReason, "missing_remote_secret")

        RemoteManager.shared.cacheRemoteSecret("keychain-secret", hostID: hostID)
        let accepted = HookServer.decodeRemoteEnvelope(data: envelope) { hostID in
            RemoteManager.shared.cachedRemoteSecret(for: hostID)
        }
        guard case .remote(let decoded, let context) = accepted else {
            XCTFail("Expected cached secret to authenticate remote envelope")
            return
        }
        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(context.hostID, hostID)
    }

    func testRemoteReplayNonceRejectsDuplicateRequest() {
        let context = HookServer.RemoteEnvelopeContext(
            hostID: "host-1",
            keyID: "default",
            requestNonce: "nonce-1",
            sharedSecret: "remote-secret"
        )
        var replayNonces: [String: TimeInterval] = [:]

        XCTAssertTrue(HookServer.acceptRemoteNonce(
            context,
            replayNonces: &replayNonces,
            now: 100,
            skewSeconds: 300
        ))
        XCTAssertFalse(HookServer.acceptRemoteNonce(
            context,
            replayNonces: &replayNonces,
            now: 101,
            skewSeconds: 300
        ))
    }

    func testRemoteReplayNonceIsScopedByHostAndExpires() {
        let firstHost = HookServer.RemoteEnvelopeContext(
            hostID: "host-1",
            keyID: "default",
            requestNonce: "shared-nonce",
            sharedSecret: "remote-secret"
        )
        let secondHost = HookServer.RemoteEnvelopeContext(
            hostID: "host-2",
            keyID: "default",
            requestNonce: "shared-nonce",
            sharedSecret: "remote-secret"
        )
        var replayNonces: [String: TimeInterval] = [:]

        XCTAssertTrue(HookServer.acceptRemoteNonce(
            firstHost,
            replayNonces: &replayNonces,
            now: 100,
            skewSeconds: 300
        ))
        XCTAssertTrue(HookServer.acceptRemoteNonce(
            secondHost,
            replayNonces: &replayNonces,
            now: 101,
            skewSeconds: 300
        ))
        XCTAssertFalse(HookServer.acceptRemoteNonce(
            firstHost,
            replayNonces: &replayNonces,
            now: 200,
            skewSeconds: 300
        ))
        XCTAssertTrue(HookServer.acceptRemoteNonce(
            firstHost,
            replayNonces: &replayNonces,
            now: 401,
            skewSeconds: 300
        ))
    }

    func testRemoteHealthProbeAcceptsSignedPayload() throws {
        let secret = "remote-secret"
        let hostID = "host-1"
        let nonce = "nonce-1"
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let signature = HookServer.remoteHealthSignature(
            secret: secret,
            hostID: hostID,
            nonce: nonce,
            timestamp: timestamp
        )
        let payload: [String: Any] = [
            "hook_event_name": "AgentNotifierHealth",
            "_agent_notifier_health": true,
            "_remote_host_id": hostID,
            "_remote_nonce": nonce,
            "_remote_timestamp": timestamp,
            "_remote_signature": signature,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let response = try XCTUnwrap(HookServer.remoteHealthProbeResponse(for: data, sharedSecret: secret))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])

        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual(json["host_id"] as? String, hostID)
        XCTAssertEqual(json["type"] as? String, "agent-notifier-health")
    }

    func testRemoteHealthProbeRejectsBadSignature() throws {
        let payload: [String: Any] = [
            "hook_event_name": "AgentNotifierHealth",
            "_agent_notifier_health": true,
            "_remote_host_id": "host-1",
            "_remote_nonce": "nonce-1",
            "_remote_timestamp": String(Int(Date().timeIntervalSince1970)),
            "_remote_signature": "wrong",
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let response = try XCTUnwrap(HookServer.remoteHealthProbeResponse(for: data, sharedSecret: "remote-secret"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])

        XCTAssertEqual(json["ok"] as? Bool, false)
        XCTAssertEqual(json["error"] as? String, "bad_signature")
    }

    func testRemoteEnvelopeRoundTripDecodesSignedPayload() throws {
        let payload: [String: Any] = [
            "hook_event_name": "SessionStart",
            "session_id": "sess-1",
            "_remote_host_id": "host-1",
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let envelope = HookServer.makeRemoteEnvelope(
            payload: payloadData,
            secret: "remote-secret",
            hostID: "host-1",
            timestampMS: String(Int(Date().timeIntervalSince1970 * 1000)),
            nonce: "nonce-1"
        )

        let result = HookServer.decodeRemoteEnvelope(data: envelope) { hostID in
            hostID == "host-1" ? "remote-secret" : nil
        }

        guard case .remote(let decoded, let context) = result else {
            XCTFail("Expected signed remote envelope")
            return
        }
        XCTAssertEqual(decoded, payloadData)
        XCTAssertEqual(context.hostID, "host-1")
        XCTAssertEqual(context.keyID, "default")
        XCTAssertEqual(context.requestNonce, "nonce-1")
    }

    func testRemoteEnvelopeSignatureMatchesPythonHookVector() {
        let requestSignature = HookServer.remoteEnvelopeSignature(
            secret: "remote-secret",
            direction: "request",
            hostID: "host-1",
            keyID: "default",
            timestampMS: "1234567890",
            nonce: "nonce-1",
            payloadSHA256: "abc123",
            requestNonce: nil
        )
        let responseSignature = HookServer.remoteEnvelopeSignature(
            secret: "remote-secret",
            direction: "response",
            hostID: "host-1",
            keyID: "default",
            timestampMS: "1234567890",
            nonce: "nonce-2",
            payloadSHA256: "def456",
            requestNonce: "nonce-1"
        )

        XCTAssertEqual(requestSignature, "536c073fa3c44e51e28ab193c56abd12bcc2ca03d4765b2a7b6224b3531c5a56")
        XCTAssertEqual(responseSignature, "863ee55a172de3c19951d1b21d24e30c2498e2a8a9fa389c3fabc739c24c37b8")
    }

    func testUnsignedRemoteEventIsRejected() throws {
        let payload: [String: Any] = [
            "hook_event_name": "SessionStart",
            "session_id": "sess-1",
            "_remote_host_id": "host-1",
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)

        let result = HookServer.decodeRemoteEnvelope(data: payloadData) { _ in "remote-secret" }

        guard case .rejected(let reason) = result else {
            XCTFail("Expected unsigned remote event to be rejected")
            return
        }
        XCTAssertEqual(reason, "unsigned_remote_event")
    }

    func testRemoteResponseEnvelopeBindsRequestNonce() throws {
        let responseData = Data(#"{"ok":true}"#.utf8)
        let envelope = HookServer.makeRemoteEnvelope(
            payload: responseData,
            secret: "remote-secret",
            hostID: "host-1",
            direction: "response",
            requestNonce: "request-nonce-1",
            timestampMS: "1234567890",
            nonce: "response-nonce-1"
        )
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: envelope) as? [String: Any])
        let auth = try XCTUnwrap(raw["auth"] as? [String: Any])

        XCTAssertEqual(raw["protocol"] as? String, "agent-notifier.remote.v2")
        XCTAssertEqual(auth["direction"] as? String, "response")
        XCTAssertEqual(auth["host_id"] as? String, "host-1")
        XCTAssertEqual(auth["request_nonce"] as? String, "request-nonce-1")
        XCTAssertNotNil(auth["hmac_sha256"] as? String)
    }
}
