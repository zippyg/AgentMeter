#if canImport(CryptoKit)
import CodexBarCore
import CryptoKit
import Foundation
import Network
import Testing
@testable import AgentMeter

struct AgentMeterPushTests {
    @Test
    func jwtUsesES256WithAppleClaimsAndRawSignature() throws {
        let key = P256.Signing.PrivateKey()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let jwt = try AgentMeterPushSender.makeJWT(
            key: .init(id: "TESTKEY000", team: "TESTTEAM00", pem: key.pemRepresentation), now: now)
        let parts = jwt.split(separator: ".")
        try #require(parts.count == 3)
        let header = try JSONDecoder().decode([String: String].self, from: self.decode(parts[0]))
        #expect(header == ["alg": "ES256", "kid": "TESTKEY000"])
        let claims = try #require(JSONSerialization.jsonObject(with: self.decode(parts[1])) as? [String: Any])
        #expect(claims.count == 2)
        #expect(claims["iss"] as? String == "TESTTEAM00")
        #expect(claims["iat"] as? Int == 1_800_000_000)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: self.decode(parts[2]))
        #expect(key.publicKey.isValidSignature(signature, for: Data(parts.prefix(2).joined(separator: ".").utf8)))
    }

    @Test
    func payloadPreservesSafeCopyAndMasksUnsafeFields() throws {
        let clean = try #require(AgentMeterPushSender.payload(title: "Move a work seat", body: "Use Login 2.", sound: true))
        let contents = String(decoding: clean, as: UTF8.self)
        #expect(contents.contains("Move a work seat"))
        #expect(contents.contains("Use Login 2."))
        #expect(contents.contains("default"))
        let sanitized = try #require(AgentMeterPushSender.payload(
            title: "Account name@example.invalid", body: "API_KEY=sample", sound: false))
        let text = String(decoding: sanitized, as: UTF8.self)
        #expect(text.contains("AgentMeter alert"))
        #expect(!text.contains("@"))
        #expect(!AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(sanitized))
    }

    @Test
    func pushRegistrationRequiresValidPairingSignatureAndBindsTheBody() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let authorizer = AgentMeterBridgeRequestAuthorizer()
        let device = AgentMeterPushDevice(token: String(repeating: "aa", count: 32), environment: .sandbox)
        let body = try JSONEncoder().encode(device)
        let pairingToken = String(repeating: "A", count: 32)
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let deviceID = UUID().uuidString.lowercased()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(suite).appendingPathComponent("snapshot.json")
        let route = AgentMeterLiveSyncHTTPConnection(
            connection: NWConnection(host: "localhost", port: 1, using: .tcp),
            queue: DispatchQueue(label: "push-token-test"),
            fileURL: fileURL,
            snapshotReader: AgentMeterLiveSnapshotReader(fileURL: fileURL),
            tokenProvider: { $0 == deviceID ? pairingToken : nil },
            authorizer: authorizer,
            pairingCoordinator: .shared,
            onComplete: { _ in })
        func register(signedWith key: String?, signedBody: Data) throws -> String {
            var headers = "POST /push-token HTTP/1.1\r\nX-AgentMeter-Bridge-Device: \(deviceID)"
            headers += "\r\nContent-Length: \(body.count)"
            if let key {
                let nonce = UUID().uuidString
                let signature = AgentMeterBridgeRequestAuth.signature(
                    method: "POST", path: "/push-token", timestamp: timestamp, nonce: nonce, token: key, body: signedBody)
                headers += "\r\nX-AgentMeter-Bridge-Timestamp: \(timestamp)"
                headers += "\r\nX-AgentMeter-Bridge-Nonce: \(nonce)\r\nX-AgentMeter-Bridge-Signature: \(signature)"
            }
            let request = try AgentMeterLiveSyncHTTPRequest(data: Data(headers.utf8))
            let response = try #require(route.pushTokenResponse(request: request, body: body, defaults: defaults))
            return String(decoding: response.data, as: UTF8.self)
        }
        #expect(try register(signedWith: nil, signedBody: body).hasPrefix("HTTP/1.1 401"))
        #expect(try register(signedWith: "wrong", signedBody: body).hasPrefix("HTTP/1.1 401"))
        #expect(try register(signedWith: pairingToken, signedBody: Data()).hasPrefix("HTTP/1.1 401"))
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults).isEmpty)
        #expect(try register(signedWith: pairingToken, signedBody: body).hasPrefix("HTTP/1.1 200"))
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults) == [deviceID: device])
    }

    @Test(arguments: [
        ["ExpiredProviderToken"],
        ["InvalidProviderToken", "InvalidProviderToken"],
    ])
    func rejectedProviderTokenIsRegeneratedAndRetriedOnce(reasons: [String]) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let device = AgentMeterPushDevice(token: "aabb", environment: .sandbox)
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { $0["phone"] = device }
        let credentials = try self.credentials()
        let recorder = RequestRecorder()
        let sender = AgentMeterPushSender(credentials: credentials) { request in
            #expect(request.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ") == true)
            let index = await recorder.record(request)
            guard reasons.indices.contains(index) else { return (Data(), 200) }
            return (Data(#"{"reason":"\#(reasons[index])"}"#.utf8), 403)
        }
        await sender.send(kind: "switch", title: "Moved", body: "Test", defaultsSuite: suite)
        #expect(await recorder.requests.count == 2)
        #expect(credentials.loadCount == 2)
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults) == ["phone": device])
        let result = reasons.count == 1 ? "Accepted by APNs" : "APNs 403 InvalidProviderToken"
        #expect(defaults.string(forKey: AgentMeterPushSender.lastResultKey) == result)
    }

    @Test @MainActor
    func phoneDeliveryIncludesSignInAndUsesFixedSwitchFailureCopy() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) {
            $0["phone"] = .init(token: "aabb", environment: .sandbox)
        }
        let recorder = RequestRecorder()
        let sender = AgentMeterPushSender(credentials: try self.credentials()) { request in
            await recorder.record(request)
            return (Data(), 200)
        }
        let error = "Failed to open /private/example/keychain"
        let signIn = PoolAlertPlanner.Post(
            id: "sign-in", kind: "claude-sign-in", provider: .claude, title: "Claude needs sign-in",
            body: "Sign in on your Mac.", level: .timeSensitive)
        let failure = PoolAlertPlanner.Post(
            id: "failure", kind: "claude-switch-failed", provider: .claude, title: "Claude switch failed",
            body: error, level: .timeSensitive)
        for post in [signIn, failure] {
            await AppNotifications.sendPush(
                kind: post.pushKind, title: post.title, body: post.body, pushBody: post.pushBody, sound: true,
                eventID: post.id, sender: sender, defaultsSuite: suite)
        }
        let requests = await recorder.requests
        try #require(requests.count == 2)
        #expect(requests.compactMap { $0.value(forHTTPHeaderField: "apns-collapse-id") } == ["sign-in", "failure"])
        let payload = try #require(requests[1].httpBody)
        let contents = String(decoding: payload, as: UTF8.self)
        #expect(contents.contains("Switch accounts manually on your Mac."))
        #expect(!contents.contains("keychain"))
        #expect(failure.body == error)
    }

    @Test(arguments: [410, 400])
    func invalidAPNsDeviceIsDropped(status: Int) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { devices in
            devices["phone"] = .init(token: String(repeating: "aa", count: 32), environment: .sandbox)
        }
        let sender = AgentMeterPushSender(credentials: try self.credentials()) { request in
            #expect(request.url?.host == "api.sandbox.push.apple.com")
            #expect(request.value(forHTTPHeaderField: "apns-topic") == "com.saintyhird.agentmeter")
            let reason = status == 410 ? "Unregistered" : "BadDeviceToken"
            return (Data(#"{"reason":"\#(reason)"}"#.utf8), status)
        }
        await sender.send(kind: "test", title: "Test", body: "Test", defaultsSuite: suite)
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults).isEmpty)
    }

    @Test
    func rateLimitIsPerKindAndTitleWhileCollapseIDIsPerKind() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { devices in
            devices["phone"] = .init(token: String(repeating: "bb", count: 32), environment: .production)
        }
        let recorder = RequestRecorder()
        let sender = AgentMeterPushSender(credentials: try self.credentials()) { request in
            #expect(request.url?.host == "api.push.apple.com")
            await recorder.record(request)
            return (Data(), 200)
        }
        let start = ContinuousClock.now
        for (kind, title, seconds) in [
            ("switch", "Moved", 0), ("switch", "Moved", 59), ("switch", "Back on", 59),
            ("pool-dry", "Moved", 59), ("switch", "Moved", 60),
        ] {
            await sender.send(
                kind: kind, title: title, body: "Test", defaultsSuite: suite, instant: start + .seconds(seconds))
        }
        let requests = await recorder.requests
        #expect(requests.compactMap { $0.value(forHTTPHeaderField: "apns-collapse-id") } == [
            "switch", "switch", "pool-dry", "switch",
        ])
        let payloads = requests.compactMap(\.httpBody).map { String(decoding: $0, as: UTF8.self) }
        #expect(payloads.map { $0.contains("Back on") } == [false, true, false, false])
    }

    @Test
    func switchEventsWithTheSameTitleHaveIndependentPushRequests() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) {
            $0["phone"] = .init(token: "aabb", environment: .sandbox)
        }
        let recorder = RequestRecorder()
        let sender = AgentMeterPushSender(credentials: try self.credentials()) { request in
            await recorder.record(request)
            return (Data(), 200)
        }
        for event in ["switch-1", "switch-1", "switch-2"] {
            await sender.send(kind: "claude-switch", title: "Claude moved to Personal", body: "Test",
                              eventID: event, defaultsSuite: suite)
        }
        let requests = await recorder.requests
        #expect(requests.compactMap { $0.value(forHTTPHeaderField: "apns-collapse-id") } == ["switch-1", "switch-2"])
    }

    private func decode(_ text: Substring) throws -> Data {
        #expect(!text.contains("="))
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return try #require(Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)))
    }

    private func credentials() throws -> TestCredentialStore {
        let key = AgentMeterPushSender.Key(id: "TESTKEY000", team: "TESTTEAM00", pem: P256.Signing.PrivateKey().pemRepresentation)
        return TestCredentialStore(key: String(decoding: try JSONEncoder().encode(key), as: UTF8.self))
    }
}

private actor RequestRecorder {
    private(set) var requests: [URLRequest] = []

    @discardableResult
    func record(_ request: URLRequest) -> Int {
        let index = self.requests.count
        self.requests.append(request)
        return index
    }
}

private final class TestCredentialStore: AgentMeterCredentialStoring, @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private var loads = 0

    var loadCount: Int { self.lock.withLock { self.loads } }

    init(key: String) { self.key = key }

    func store(_ secret: String, for reference: AgentMeterCredentialReference) throws {}
    func load(reference: AgentMeterCredentialReference) throws -> String? {
        self.lock.withLock { self.loads += 1 }
        return self.key
    }
    func delete(reference: AgentMeterCredentialReference) throws {}
}
#endif
