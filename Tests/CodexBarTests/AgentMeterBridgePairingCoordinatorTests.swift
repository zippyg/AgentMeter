import CodexBarCore
import CryptoKit
import Foundation
import Testing
@testable import AgentMeter

struct AgentMeterBridgePairingCoordinatorTests {
    private static let firstAddress = Data([192, 0, 2, 1])

    @Test
    func `SPAKE2 peers derive the same key`() throws {
        let phone = try AgentMeterPairingCodeExchange(code: "012345", session: "fixture", phone: true)
        let mac = try AgentMeterPairingCodeExchange(code: "012345", session: "fixture", phone: false)
        let phoneKey = try phone.key(peerShare: mac.share)
        let macKey = try mac.key(peerShare: phone.share)
        #expect(phoneKey == macKey)
    }

    @Test
    func `closing the sheet invalidates only its own code and unfinished exchanges`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let old = try Self.codeInvitation(coordinator)
        let current = try Self.codeInvitation(coordinator)
        coordinator.invalidateCode(sessionID: old.sessionID)
        #expect(coordinator.startCodePairing() == current.url)

        let client = try Self.tryCode(current.code, invitation: current, coordinator: coordinator)
        coordinator.invalidateCode(sessionID: current.sessionID)
        #expect(coordinator.startCodePairing() == nil)
        let phone = try AgentMeterPairingCodeExchange(code: current.code, session: current.sessionID, phone: true)
        #expect(coordinator.exchangeCodeShare(
            sessionID: current.sessionID, phoneShare: phone.share, remoteAddress: Self.firstAddress)
            == .failure(.sessionNotFound))
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        #expect(coordinator.finishCodePairing(
            sessionID: current.sessionID, attempt: client.attempt, proof: client.proof,
            defaults: defaults, store: InMemoryPairingCredentialStore()) == .failure(.sessionNotFound))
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
            sessionID: invitation.sessionID, phoneShare: phone.share, remoteAddress: Self.firstAddress, now: now.addingTimeInterval(300))
            == .failure(.sessionExpired))
        let second = try Self.codeInvitation(coordinator, now: now)
        let third = try Self.codeInvitation(coordinator, now: now)
        #expect(second.sessionID != third.sessionID)
        #expect(coordinator.startCodePairing(now: now) == third.url)
        #expect(coordinator.exchangeCodeShare(sessionID: second.sessionID, phoneShare: phone.share, remoteAddress: Self.firstAddress, now: now)
            == .failure(.sessionNotFound))
    }

    @Test
    func `five wrong codes exhaust the server attempt limit`() throws {
        let coordinator = AgentMeterBridgePairingCoordinator()
        let invitation = try Self.codeInvitation(coordinator)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let store = InMemoryPairingCredentialStore()
        let wrongCode = invitation.code == "000000" ? "000001" : "000000"
        let phone = try AgentMeterPairingCodeExchange(code: wrongCode, session: invitation.sessionID, phone: true)
        for index in 1...5 {
            let address = Data([192, 0, 2, UInt8((index + 1) / 2)])
            let client = try Self.tryCode(
                wrongCode, invitation: invitation, coordinator: coordinator, remoteAddress: address)
            #expect(coordinator.finishCodePairing(
                sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
                defaults: defaults, store: store) == .failure(index == 5 ? .tooManyAttempts : .badProof))
            #expect(coordinator.finishCodePairing(
                sessionID: invitation.sessionID, attempt: client.attempt, proof: client.proof,
                defaults: defaults, store: store) == .failure(.invalidRequest))
            if index == 2 {
                #expect(coordinator.exchangeCodeShare(
                    sessionID: invitation.sessionID, phoneShare: phone.share, remoteAddress: address)
                    == .failure(.addressLimitReached))
                #expect(coordinator.startCodePairing() == invitation.url)
            }
            #expect(coordinator.isCodeUsedUp(sessionID: invitation.sessionID) == (index >= 2))
        }
        #expect(coordinator.startCodePairing() == nil)
        #expect(coordinator.exchangeCodeShare(
            sessionID: invitation.sessionID, phoneShare: phone.share, remoteAddress: Self.firstAddress)
            == .failure(.tooManyAttempts))
        #expect(AgentMeterBridgeTokenStore.pairedDeviceCount(defaults: defaults) == 0)
        let next = try Self.codeInvitation(coordinator)
        #expect(!coordinator.isCodeUsedUp(sessionID: next.sessionID))
        _ = try Self.tryCode(next.code, invitation: next, coordinator: coordinator)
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
            directPort: 54042, now: now))
    }

    private static func tryCode(
        _ code: String, invitation: AgentMeterBridgePairingInvitation, coordinator: AgentMeterBridgePairingCoordinator,
        remoteAddress: Data = Self.firstAddress)
        throws -> (attempt: String, proof: String, context: Data, payloadKey: SymmetricKey)
    {
        let session = invitation.sessionID
        let phone = try AgentMeterPairingCodeExchange(code: code, session: session, phone: true)
        let reply = try coordinator.exchangeCodeShare(
            sessionID: session, phoneShare: phone.share, remoteAddress: remoteAddress).get()
        let attempt = try #require(reply["attempt"])
        let macShare = try #require(reply["share"].flatMap(Data.init(agentMeterBase64URL:)))
        let context = AgentMeterPairingCodeExchange.context(session: session, attempt: attempt)
        let key = try phone.key(peerShare: macShare)
        return (
            attempt, AgentMeterPairingCodeExchange.proof(key: key, context: context).agentMeterBase64URLEncodedString(),
            context, AgentMeterPairingCodeExchange.derive(key, purpose: "payload", context: context))
    }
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
