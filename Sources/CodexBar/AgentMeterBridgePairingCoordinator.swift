import CodexBarCore
import CryptoKit
import Foundation
import Security

struct AgentMeterBridgePairingInvitation: Equatable, Identifiable, Sendable {
    let serviceName: String
    let serviceType: String
    let sessionID: String
    let code: String
    let directHost: String?
    let tailscaleHost: String?
    let directPort: UInt16?
    let url: URL

    var id: String { self.sessionID }
}

enum AgentMeterBridgePairingError: Error, Equatable {
    case invalidRequest
    case sessionNotFound
    case sessionExpired
    case tooManyAttempts
    case addressLimitReached
    case badProof
    case keychainUnavailable
    case encryptionFailed
}

final class AgentMeterBridgePairingCoordinator: @unchecked Sendable {
    static let shared = AgentMeterBridgePairingCoordinator()

    private struct PendingSession {
        let serviceName: String
        let serviceType: String
        let sessionID: String
        let code: String
        let url: URL
        var codeExchanges: [String: SymmetricKey] = [:]
        let directHost: String?
        let tailscaleHost: String?
        let directPort: UInt16?
        let createdAt: Date
        var attemptsByAddress: [Data: Int] = [:]
        var attempts = 0
    }

    private struct PairingResponse: Codable {
        let schemaVersion: Int
        let sessionID: String
        let deviceID: String
        let encryptedPayload: String
    }

    private struct PairingPayload: Codable {
        let schemaVersion: Int
        let serviceName: String
        let serviceType: String
        let token: String
        let deviceID: String
        let directHost: String?
        let tailscaleHost: String?
        let directPort: UInt16?
    }

    private let lock = NSLock()
    private var currentCodeSession: PendingSession?
    private let sessionTTL: TimeInterval
    private let maxAttempts: Int

    private static let maxAttemptsPerAddress = 2

    init(sessionTTL: TimeInterval = 5 * 60, maxAttempts: Int = 5) {
        self.sessionTTL = sessionTTL
        self.maxAttempts = maxAttempts
    }

    func createInvitation(
        serviceName: String,
        serviceType: String = AgentMeterBridgeTokenStore.serviceType,
        directHost: String?,
        tailscaleHost: String? = nil,
        directPort: UInt16?,
        now: Date = Date())
        -> AgentMeterBridgePairingInvitation?
    {
        let code = String(format: "%06d", Int.random(in: 0 ..< 1_000_000))
        guard let sessionID = Self.randomBase64URL(byteCount: 16),
              let url = Self.invitationURL(
                  serviceName: serviceName,
                  serviceType: serviceType,
                  sessionID: sessionID,
                  directEndpoint: (directHost, tailscaleHost, directPort))
        else { return nil }
        self.lock.withLock {
            self.currentCodeSession = PendingSession(
                serviceName: serviceName,
                serviceType: serviceType,
                sessionID: sessionID,
                code: code,
                url: url,
                directHost: directHost,
                tailscaleHost: tailscaleHost,
                directPort: directPort,
                createdAt: now)
        }
        return AgentMeterBridgePairingInvitation(
            serviceName: serviceName,
            serviceType: serviceType,
            sessionID: sessionID,
            code: code,
            directHost: directHost,
            tailscaleHost: tailscaleHost,
            directPort: directPort,
            url: url)
    }

    func invalidateCode(sessionID: String) {
        self.lock.withLock {
            if self.currentCodeSession?.sessionID == sessionID {
                self.currentCodeSession = nil
            }
        }
    }

    func isCodeUsedUp(sessionID: String) -> Bool {
        self.lock.withLock {
            guard let session = self.currentCodeSession, session.sessionID == sessionID else { return false }
            return session.attempts >= self.maxAttempts
                || session.attemptsByAddress.values.contains { $0 >= Self.maxAttemptsPerAddress }
        }
    }

    func startCodePairing(now: Date = Date()) -> URL? {
        self.lock.withLock {
            guard let session = self.currentCodeSession,
                  now.timeIntervalSince(session.createdAt) < self.sessionTTL,
                  session.attempts < self.maxAttempts
            else { return nil }
            return session.url
        }
    }

    func exchangeCodeShare(sessionID: String, phoneShare: Data, remoteAddress: Data, now: Date = Date())
        -> Result<[String: String], AgentMeterBridgePairingError>
    {
        self.lock.withLock {
            guard var session = self.currentCodeSession, session.sessionID == sessionID else {
                return .failure(.sessionNotFound)
            }
            guard now.timeIntervalSince(session.createdAt) < self.sessionTTL else {
                self.currentCodeSession = nil
                return .failure(.sessionExpired)
            }
            guard session.attempts < self.maxAttempts else { return .failure(.tooManyAttempts) }
            guard session.attemptsByAddress[remoteAddress, default: 0] < Self.maxAttemptsPerAddress else {
                return .failure(.addressLimitReached)
            }
            session.attempts += 1
            session.attemptsByAddress[remoteAddress, default: 0] += 1
            self.currentCodeSession = session
            guard let exchange = try? AgentMeterPairingCodeExchange(code: session.code, session: sessionID, phone: false),
                  let key = try? exchange.key(peerShare: phoneShare),
                  let attempt = Self.randomBase64URL(byteCount: 16)
            else { return .failure(.invalidRequest) }
            session.codeExchanges[attempt] = key
            self.currentCodeSession = session
            return .success(["attempt": attempt, "share": exchange.share.agentMeterBase64URLEncodedString()])
        }
    }

    func finishCodePairing(
        sessionID: String, attempt: String, proof: String, now: Date = Date(),
        defaults: UserDefaults = .standard,
        store: any AgentMeterCredentialStoring = AgentMeterKeychainCredentialStore())
        -> Result<Data, AgentMeterBridgePairingError>
    {
        let context = AgentMeterPairingCodeExchange.context(session: sessionID, attempt: attempt)
        let result: Result<(PendingSession, SymmetricKey), AgentMeterBridgePairingError> = self.lock.withLock {
            guard var session = self.currentCodeSession, session.sessionID == sessionID else {
                return .failure(.sessionNotFound)
            }
            guard now.timeIntervalSince(session.createdAt) < self.sessionTTL else {
                self.currentCodeSession = nil
                return .failure(.sessionExpired)
            }
            guard let key = session.codeExchanges.removeValue(forKey: attempt) else {
                return .failure(.invalidRequest)
            }
            let expected = AgentMeterPairingCodeExchange.proof(key: key, context: context)
            guard AgentMeterBridgeRequestAuth.constantTimeEquals(proof, expected.agentMeterBase64URLEncodedString())
            else {
                self.currentCodeSession = session
                return .failure(session.attempts == self.maxAttempts ? .tooManyAttempts : .badProof)
            }
            self.currentCodeSession = nil
            return .success((session, key))
        }
        return result.flatMap { session, key in
            let payloadKey = AgentMeterPairingCodeExchange.derive(key, purpose: "payload", context: context)
            return Self.seal(session: session, key: payloadKey, context: context, defaults: defaults, store: store)
        }
    }

    private static func seal(
        session: PendingSession, key: SymmetricKey, context: Data, defaults: UserDefaults,
        store: any AgentMeterCredentialStoring)
        -> Result<Data, AgentMeterBridgePairingError>
    {
        guard let secret = AgentMeterBridgeTokenStore.createDeviceSecret(defaults: defaults, store: store) else {
            return .failure(.keychainUnavailable)
        }

        let payload = PairingPayload(
            schemaVersion: 1,
            serviceName: session.serviceName,
            serviceType: session.serviceType,
            token: secret.token,
            deviceID: secret.deviceID,
            directHost: session.directHost,
            tailscaleHost: session.tailscaleHost,
            directPort: session.directPort)
        do {
            let payloadData = try JSONEncoder().encode(payload)
            let sealed = try ChaChaPoly.seal(payloadData, using: key, authenticating: context)
            let response = PairingResponse(
                schemaVersion: 1,
                sessionID: session.sessionID,
                deviceID: secret.deviceID,
                encryptedPayload: sealed.combined.agentMeterBase64URLEncodedString())
            let responseData = try JSONEncoder().encode(response)
            return .success(responseData)
        } catch {
            return .failure(.encryptionFailed)
        }
    }

    private static func invitationURL(
        serviceName: String,
        serviceType: String,
        sessionID: String,
        directEndpoint: (lan: String?, tailscale: String?, port: UInt16?))
        -> URL?
    {
        var components = URLComponents()
        components.scheme = "agentmeter"
        components.host = "pair"
        var queryItems = [
            URLQueryItem(name: "v", value: "3"),
            URLQueryItem(name: "service", value: serviceName),
            URLQueryItem(name: "type", value: serviceType),
            URLQueryItem(name: "session", value: sessionID),
        ]
        if let directPort = directEndpoint.port {
            let hosts = [("host", directEndpoint.lan), ("tailscaleHost", directEndpoint.tailscale)]
                .compactMap { name, host -> URLQueryItem? in
                    guard let host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                    return URLQueryItem(name: name, value: host)
                }
            if !hosts.isEmpty {
                queryItems.append(contentsOf: hosts)
                queryItems.append(URLQueryItem(name: "port", value: "\(directPort)"))
            }
        }
        components.queryItems = queryItems
        return components.url
    }

    private static func randomBase64URL(byteCount: Int) -> String? {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        return Data(bytes).agentMeterBase64URLEncodedString()
    }
}

extension Data {
    init?(agentMeterBase64URL value: String) {
        var normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }
        self.init(base64Encoded: normalized)
    }

    func agentMeterBase64URLEncodedString() -> String {
        self.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
