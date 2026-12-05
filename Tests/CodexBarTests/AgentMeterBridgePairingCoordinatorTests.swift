import CodexBarCore
import CryptoKit
import Foundation
import Testing
@testable import AgentMeter

struct AgentMeterBridgePairingCoordinatorTests {
    @Test
    func `secure pairing invitation does not expose token or code`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try #require(coordinator.createInvitation(
            serviceName: "AgentMeter Test Mac",
            directHost: "192.0.2.10",
            tailscaleHost: "100.64.12.3",
            directPort: 49200))
        let items = URLComponents(url: invitation.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }

        #expect(invitation.url.scheme == "agentmeter")
        #expect(invitation.url.host == "pair")
        #expect(value("v") == "2")
        #expect(value("service") == "AgentMeter Test Mac")
        #expect(value("session") == invitation.sessionID)
        #expect(value("macKey") == invitation.publicKey)
        #expect(value("host") == "192.0.2.10")
        #expect(value("tailscaleHost") == "100.64.12.3")
        #expect(value("port") == "49200")
        #expect(value("token") == nil)
        #expect(value("code") == nil)
        #expect(invitation.code.count == 12)
        #expect(invitation.code.allSatisfy { Self.pairingCodeAlphabet.contains($0) })
        #expect(invitation.displayCode.split(separator: " ").map(\.count) == [4, 4, 4])
        #expect(!invitation.url.absoluteString.contains(invitation.code))
    }

    @Test
    func `secure pairing completes with encrypted per device token`() throws {
        let suite = "AgentMeterBridgePairingCoordinatorTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryPairingCredentialStore()
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try #require(coordinator.createInvitation(
            serviceName: "AgentMeter Test Mac",
            directHost: "127.0.0.1",
            tailscaleHost: "100.64.12.3",
            directPort: 54042))
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let clientPublicKey = privateKey.publicKey.rawRepresentation.agentMeterBase64URLEncodedString()
        let macPublicKeyData = try #require(Data(agentMeterBase64URL: invitation.publicKey))
        let macPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: macPublicKeyData)
        let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: macPublicKey)
        let context = AgentMeterBridgePairingCrypto.context(
            sessionID: invitation.sessionID,
            macPublicKey: invitation.publicKey,
            clientPublicKey: clientPublicKey)
        let proofKey = AgentMeterBridgePairingCrypto.derivedKey(
            from: sharedSecret,
            purpose: "proof",
            context: context)
        let proof = AgentMeterBridgePairingCrypto.proof(code: invitation.code, key: proofKey, context: context)

        let result = coordinator.complete(
            sessionID: invitation.sessionID,
            clientPublicKey: clientPublicKey,
            proof: proof,
            defaults: defaults,
            store: store)
        let responseData: Data
        switch result {
        case let .success(data):
            responseData = data
        case let .failure(error):
            Issue.record("Pairing failed with \(error)")
            return
        }

        let response = try JSONDecoder().decode(PairingResponse.self, from: responseData)
        let payloadKey = AgentMeterBridgePairingCrypto.derivedKey(
            from: sharedSecret,
            purpose: "payload",
            context: context)
        let sealedData = try #require(Data(agentMeterBase64URL: response.encryptedPayload))
        let payloadData = try ChaChaPoly.open(
            ChaChaPoly.SealedBox(combined: sealedData),
            using: payloadKey,
            authenticating: context)
        let payload = try JSONDecoder().decode(PairingPayload.self, from: payloadData)

        #expect(response.schemaVersion == 1)
        #expect(payload.schemaVersion == 1)
        #expect(response.deviceID == payload.deviceID)
        #expect(payload.serviceName == "AgentMeter Test Mac")
        #expect(payload.serviceType == AgentMeterBridgeTokenStore.serviceType)
        #expect(payload.directHost == "127.0.0.1")
        #expect(payload.directPort == 54042)
        let json = try #require(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        #expect(json["tailscaleHost"] as? String == "100.64.12.3")
        #expect(payload.token.count >= 32)
        #expect(AgentMeterBridgeTokenStore.tokenForRequest(
            deviceID: payload.deviceID,
            defaults: defaults,
            store: store) == payload.token)
    }

    @Test
    func `bad pairing proof does not create paired device`() throws {
        let suite = "AgentMeterBridgePairingCoordinatorTests-bad-proof-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryPairingCredentialStore()
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try #require(coordinator.createInvitation(
            serviceName: "AgentMeter Test Mac",
            directHost: nil,
            directPort: nil))
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let clientPublicKey = privateKey.publicKey.rawRepresentation.agentMeterBase64URLEncodedString()

        let result = coordinator.complete(
            sessionID: invitation.sessionID,
            clientPublicKey: clientPublicKey,
            proof: "not-a-valid-proof",
            defaults: defaults,
            store: store)

        #expect(result == .failure(.badProof))
        #expect(AgentMeterBridgeTokenStore.tokenForRequest(
            deviceID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            defaults: defaults,
            store: store) == nil)
    }
    @Test
    func `one time code expires at five minutes and a new code replaces the old session`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let now = Date()
        let invitation = try Self.codeInvitation(coordinator, now: now)
        let phone = try AgentMeterPairingCodeExchange(code: invitation.code, session: invitation.sessionID, phone: true)
        #expect(coordinator.startCodePairing(now: now.addingTimeInterval(299)) == invitation.url)
        #expect(coordinator.startCodePairing(now: now.addingTimeInterval(300)) == nil)
        #expect(coordinator.exchangeCodeShare(
            sessionID: invitation.sessionID, phoneShare: phone.share, now: now.addingTimeInterval(300))
            == .failure(.sessionExpired))
        let second = try Self.codeInvitation(coordinator, now: now)
        let third = try Self.codeInvitation(coordinator, now: now)
        #expect(second.sessionID != third.sessionID)
        #expect(coordinator.startCodePairing(now: now) == third.url)
        #expect(coordinator.exchangeCodeShare(sessionID: second.sessionID, phoneShare: phone.share, now: now)
            == .failure(.sessionNotFound))
    }

    @Test
    func `five wrong codes exhaust the server attempt limit`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try Self.codeInvitation(coordinator)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let store = InMemoryPairingCredentialStore()
        let wrongCode = invitation.code == "000000" ? "000001" : "000000"
        for index in 1...5 {
            let client = try Self.tryCode(wrongCode, invitation: invitation, coordinator: coordinator)
            #expect(coordinator.finishCodePairing(
                sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
                defaults: defaults, store: store) == .failure(index == 5 ? .tooManyAttempts : .badProof))
            #expect(coordinator.finishCodePairing(
                sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
                defaults: defaults, store: store) == .failure(.invalidRequest))
        }
        let phone = try AgentMeterPairingCodeExchange(code: invitation.code, session: invitation.sessionID, phone: true)
        #expect(coordinator.startCodePairing() == nil)
        #expect(coordinator.exchangeCodeShare(sessionID: invitation.sessionID, phoneShare: phone.share)
            == .failure(.tooManyAttempts))
        #expect(AgentMeterBridgeTokenStore.pairedDeviceCount(defaults: defaults) == 0)
    }

    @Test
    func `correct one time code seals both routes and can only be used once`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try Self.codeInvitation(coordinator)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InMemoryPairingCredentialStore()
        #expect(AgentMeterPairingCodeExchange.isValidCode(invitation.code))
        let url = try #require(coordinator.startCodePairing())
        let fields = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(fields.first { $0.name == "v" }?.value == "3")
        #expect(fields.allSatisfy { !["code", "macKey", "token"].contains($0.name) })
        let client = try Self.tryCode(invitation.code, invitation: invitation, coordinator: coordinator)
        let result = try coordinator.finishCodePairing(
            sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
            defaults: defaults, store: store).get()
        let response = try JSONDecoder().decode(PairingResponse.self, from: result)
        let sealed = try #require(Data(agentMeterBase64URL: response.encryptedPayload))
        let payloadData = try ChaChaPoly.open(
            ChaChaPoly.SealedBox(combined: sealed), using: client.payloadKey, authenticating: client.context)
        let payload = try JSONDecoder().decode(PairingPayload.self, from: payloadData)
        #expect(payload.directHost == "192.0.2.10")
        #expect(payload.tailscaleHost == "100.64.12.3")
        #expect(payload.directPort == 54042)
        #expect(AgentMeterBridgeTokenStore.tokenForRequest(
            deviceID: payload.deviceID, defaults: defaults, store: store) == payload.token)
        #expect(coordinator.startCodePairing() == nil)
        #expect(coordinator.finishCodePairing(
            sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
            defaults: defaults, store: store) == .failure(.sessionNotFound))
    }

    private static func codeInvitation(_ coordinator: AgentMeterBridgePairingCoordinator, now: Date = Date())
        throws -> AgentMeterBridgePairingInvitation
    {
        try #require(coordinator.createInvitation(
            serviceName: "AgentMeter Test Mac", directHost: "192.0.2.10", tailscaleHost: "100.64.12.3",
            directPort: 54042, now: now, oneTimeCode: true))
    }

    private static func tryCode(
        _ code: String, invitation: AgentMeterBridgePairingInvitation, coordinator: AgentMeterBridgePairingCoordinator)
        throws -> (attempt: String, proof: String, context: Data, payloadKey: SymmetricKey)
    {
        let session = invitation.sessionID
        let phone = try AgentMeterPairingCodeExchange(code: code, session: session, phone: true)
        let reply = try coordinator.exchangeCodeShare(sessionID: session, phoneShare: phone.share).get()
        let attempt = try #require(reply["attempt"])
        let macShare = try #require(reply["share"].flatMap(Data.init(agentMeterBase64URL:)))
        let context = AgentMeterPairingCodeExchange.context(session: session, attempt: attempt)
        let key = try phone.key(peerShare: macShare)
        return (
            attempt, AgentMeterPairingCodeExchange.proof(key: key, context: context).agentMeterBase64URLEncodedString(),
            context, AgentMeterPairingCodeExchange.derive(key, purpose: "payload", context: context))
    }

}

extension AgentMeterBridgePairingCoordinatorTests {
    private static let pairingCodeAlphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
}

private struct PairingResponse: Decodable {
    let schemaVersion: Int
    let deviceID: String
    let encryptedPayload: String
}

private struct PairingPayload: Decodable {
    let schemaVersion: Int
    let serviceName: String
    let serviceType: String
    let token: String
    let deviceID: String
    let directHost: String?
    let tailscaleHost: String?
    let directPort: UInt16?
}

private final class InMemoryPairingCredentialStore: AgentMeterCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AgentMeterCredentialReference: String] = [:]

    func store(_ secret: String, for reference: AgentMeterCredentialReference) throws {
        self.lock.lock()
        self.values[reference] = secret
        self.lock.unlock()
    }

    func load(reference: AgentMeterCredentialReference) throws -> String? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.values[reference]
    }

    func delete(reference: AgentMeterCredentialReference) throws {
        self.lock.lock()
        self.values.removeValue(forKey: reference)
        self.lock.unlock()
    }
}
