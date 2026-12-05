#if canImport(CryptoKit)
import CodexBarCore
import CryptoKit
import Foundation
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
            let response = request.pushTokenResponse(body: body, defaults: defaults) {
                request.authorizationResult(using: authorizer, token: pairingToken, body: body) == .allowed
            }
            return String(decoding: response.data, as: UTF8.self)
        }
        #expect(try register(signedWith: nil, signedBody: body).hasPrefix("HTTP/1.1 401"))
        #expect(try register(signedWith: "wrong", signedBody: body).hasPrefix("HTTP/1.1 401"))
        #expect(try register(signedWith: pairingToken, signedBody: Data()).hasPrefix("HTTP/1.1 401"))
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults).isEmpty)
        #expect(try register(signedWith: pairingToken, signedBody: body).hasPrefix("HTTP/1.1 200"))
        #expect(AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults) == [deviceID: device])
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
    func rateLimitIsPerKindAndAllowsAnotherPushAtSixtySeconds() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { devices in
            devices["phone"] = .init(token: String(repeating: "bb", count: 32), environment: .production)
        }
        let recorder = RequestRecorder()
        let sender = AgentMeterPushSender(credentials: try self.credentials()) { request in
            #expect(request.url?.host == "api.push.apple.com")
            if let kind = request.value(forHTTPHeaderField: "apns-collapse-id") { await recorder.record(kind) }
            return (Data(), 200)
        }
        let start = ContinuousClock.now
        for (kind, seconds) in [("switch", 0), ("switch", 59), ("pool-dry", 59), ("switch", 60)] {
            await sender.send(
                kind: kind, title: "Test", body: "Test", defaultsSuite: suite, instant: start + .seconds(seconds))
        }
        #expect(await recorder.kinds == ["switch", "pool-dry", "switch"])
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
    private(set) var kinds: [String] = []
    func record(_ kind: String) { self.kinds.append(kind) }
}

private struct TestCredentialStore: AgentMeterCredentialStoring {
    let key: String
    func store(_ secret: String, for reference: AgentMeterCredentialReference) throws {}
    func load(reference: AgentMeterCredentialReference) throws -> String? { self.key }
    func delete(reference: AgentMeterCredentialReference) throws {}
}
#endif
