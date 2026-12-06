import Foundation
import CryptoKit
import Network
import Security

struct AgentMeterBridgePairing: Equatable {
    static let defaultServiceType = "_agentmeter._tcp"

    let serviceName: String
    let serviceType: String
    let token: String
    let deviceID: String?
    let directHost: String?
    var tailscaleHost: String?
    let directPort: UInt16?

    init?(
        serviceName: String,
        serviceType: String = Self.defaultServiceType,
        token: String,
        deviceID: String? = nil,
        directHost: String? = nil,
        tailscaleHost: String? = nil,
        directPort: UInt16? = nil)
    {
        let serviceName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let serviceType = serviceType.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let directHost = directHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serviceName.isEmpty,
              serviceType == Self.defaultServiceType,
              token.count >= 32,
              deviceID.map(Self.isValidDeviceID) ?? true
        else {
            return nil
        }
        self.serviceName = serviceName
        self.serviceType = serviceType
        self.token = token
        self.deviceID = deviceID?.isEmpty == false ? deviceID : nil
        self.directHost = directHost?.isEmpty == false ? directHost : nil
        let tail = tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tailscaleHost = tail?.isEmpty == false ? tail : nil
        self.directPort = directPort
    }

    init?(url: URL) {
        guard url.scheme == "agentmeter", url.host == "pair" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        guard let serviceName = value("service"),
              let token = value("token")
        else {
            return nil
        }
        let directPort = value("port").flatMap(UInt16.init)
        self.init(
            serviceName: serviceName,
            serviceType: value("type") ?? Self.defaultServiceType,
            token: token,
            deviceID: value("device"),
            directHost: value("host"),
            tailscaleHost: value("tailscaleHost"),
            directPort: directPort)
    }

    private static func isValidDeviceID(_ value: String) -> Bool {
        guard value.count >= 16, value.count <= 64 else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }
}

struct AgentMeterBridgePairingInvitation: Equatable {
    static let currentVersion = "2"
    static let codeVersion = "3"

    var usesOneTimeCode: Bool { self.macPublicKey.isEmpty }

    let serviceName: String
    let serviceType: String
    let sessionID: String
    let macPublicKey: String
    let directHost: String?
    let tailscaleHost: String?
    let directPort: UInt16?

    init?(
        serviceName: String,
        serviceType: String = AgentMeterBridgePairing.defaultServiceType,
        sessionID: String,
        macPublicKey: String,
        usesOneTimeCode: Bool = false,
        directHost: String? = nil,
        tailscaleHost: String? = nil,
        directPort: UInt16? = nil)
    {
        let serviceName = serviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let serviceType = serviceType.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionID = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let macPublicKey = macPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let directHost = directHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serviceName.isEmpty,
              serviceType == AgentMeterBridgePairing.defaultServiceType,
              Self.isValidBase64URL(sessionID, minDecodedBytes: 16),
              usesOneTimeCode ? macPublicKey.isEmpty : Self.isValidBase64URL(macPublicKey, minDecodedBytes: 32)
        else {
            return nil
        }
        self.serviceName = serviceName
        self.serviceType = serviceType
        self.sessionID = sessionID
        self.macPublicKey = macPublicKey
        self.directHost = directHost?.isEmpty == false ? directHost : nil
        let tail = tailscaleHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tailscaleHost = tail?.isEmpty == false ? tail : nil
        self.directPort = directPort
    }

    init?(url: URL) {
        guard url.scheme == "agentmeter", url.host == "pair" else { return nil }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        let usesOneTimeCode = value("v") == Self.codeVersion
        guard usesOneTimeCode || value("v") == Self.currentVersion,
              value("token") == nil,
              let serviceName = value("service"),
              let sessionID = value("session")
        else {
            return nil
        }
        self.init(
            serviceName: serviceName,
            serviceType: value("type") ?? AgentMeterBridgePairing.defaultServiceType,
            sessionID: sessionID,
            macPublicKey: value("macKey") ?? "",
            usesOneTimeCode: usesOneTimeCode,
            directHost: value("host"),
            tailscaleHost: value("tailscaleHost"),
            directPort: value("port").flatMap(UInt16.init))
    }

    private static func isValidBase64URL(_ value: String, minDecodedBytes: Int) -> Bool {
        guard value.count >= minDecodedBytes,
              value.count <= 128,
              value.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              let data = Data(agentMeterBase64URL: value)
        else {
            return false
        }
        return data.count >= minDecodedBytes
    }
}

enum AgentMeterBridgePairingStore {
    private static let keychainService = "com.zain.agentmeter.ios.bridge"
    private static let tokenAccount = "bridge-token"
    private static let serviceNameKey = "agentmeter.bridge.serviceName"
    private static let deviceIDKey = "agentmeter.bridge.deviceID"
    private static let directHostKey = "agentmeter.bridge.directHost"
    private static let tailscaleHostKey = "agentmeter.bridge.tailscaleHost"
    private static let lastRouteKey = "agentmeter.bridge.lastRoute"
    private static let directPortKey = "agentmeter.bridge.directPort"

    static func load(defaults: UserDefaults = .standard) -> AgentMeterBridgePairing? {
        guard let serviceName = defaults.string(forKey: Self.serviceNameKey),
              let token = Self.loadToken()
        else {
            return nil
        }
        let directHost = defaults.string(forKey: Self.directHostKey)
        let rawDirectPort = defaults.integer(forKey: Self.directPortKey)
        let directPort = rawDirectPort > 0 && rawDirectPort <= Int(UInt16.max) ? UInt16(rawDirectPort) : nil
        return AgentMeterBridgePairing(
            serviceName: serviceName,
            token: token,
            deviceID: defaults.string(forKey: Self.deviceIDKey),
            directHost: directHost,
            tailscaleHost: defaults.string(forKey: Self.tailscaleHostKey),
            directPort: directPort)
    }

    static func save(_ pairing: AgentMeterBridgePairing, defaults: UserDefaults = .standard) throws {
        try Self.storeToken(pairing.token)
        defaults.set(pairing.serviceName, forKey: Self.serviceNameKey)
        if let deviceID = pairing.deviceID {
            defaults.set(deviceID, forKey: Self.deviceIDKey)
        } else {
            defaults.removeObject(forKey: Self.deviceIDKey)
        }
        defaults.set(pairing.directHost, forKey: Self.directHostKey)
        defaults.set(pairing.tailscaleHost, forKey: Self.tailscaleHostKey)
        defaults.set(pairing.directPort.map { Int($0) }, forKey: Self.directPortKey)
        defaults.removeObject(forKey: Self.lastRouteKey)
    }

    static func rememberTailscaleHost(_ host: String, defaults: UserDefaults = .standard) {
        defaults.set(host, forKey: Self.tailscaleHostKey)
    }

    static func lastRoute(defaults: UserDefaults = .standard) -> AgentMeterBridgeRoute? {
        defaults.string(forKey: Self.lastRouteKey).flatMap(AgentMeterBridgeRoute.init(rawValue:))
    }

    static func remember(_ route: AgentMeterBridgeRoute, defaults: UserDefaults = .standard) {
        defaults.set(route.rawValue, forKey: Self.lastRouteKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.serviceNameKey)
        defaults.removeObject(forKey: Self.deviceIDKey)
        defaults.removeObject(forKey: Self.directHostKey)
        defaults.removeObject(forKey: Self.directPortKey)
        defaults.removeObject(forKey: Self.tailscaleHostKey)
        defaults.removeObject(forKey: Self.lastRouteKey)
        Self.deleteToken()
    }

    private static func loadToken() -> String? {
        var query = Self.baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty
        else {
            return nil
        }
        return token
    }

    private static func storeToken(_ token: String) throws {
        let data = Data(token.utf8)
        let query = Self.baseQuery()
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw AgentMeterBridgeError.keychainUnavailable
        }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
            throw AgentMeterBridgeError.keychainUnavailable
        }
    }

    private static func deleteToken() {
        SecItemDelete(Self.baseQuery() as CFDictionary)
    }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.tokenAccount,
        ]
    }
}

enum AgentMeterBridgeRoute: String, Equatable {
    case home, tailscale

    var title: String {
        switch self {
        case .home: "Home network"
        case .tailscale: "Tailscale"
        }
    }
}

enum AgentMeterBridgeError: Error, LocalizedError, Equatable {
    case notPaired
    case discoveryTimedOut
    case unreachable
    case connectionFailed
    case unauthorized
    case badResponse
    case snapshotRejected
    case keychainUnavailable
    case pairingCodeMismatch
    case pairingUnavailable
    case pairingDidNotFinish

    var errorDescription: String? {
        switch self {
        case .notPaired:
            "Not paired"
        case .unreachable:
            "Mac unreachable: turn on Tailscale on this phone"
        case .discoveryTimedOut:
            "Mac bridge not found"
        case .connectionFailed:
            "Bridge connection failed"
        case .unauthorized:
            "Pairing token rejected"
        case .badResponse:
            "Bridge response was invalid"
        case .snapshotRejected:
            "Snapshot failed validation"
        case .keychainUnavailable:
            "Keychain unavailable"
        case .pairingCodeMismatch:
            "Pairing code was not accepted"
        case .pairingUnavailable:
            "Start a new pairing code on the Mac"
        case .pairingDidNotFinish:
            "Pairing did not finish. Make a new code on the Mac."
        }
    }
}

final class AgentMeterBridgeClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.zain.agentmeter.ios.bridge")

    private struct PairingResponse: Decodable {
        let schemaVersion: Int
        let sessionID: String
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

    func fetchSnapshot(
        pairing: AgentMeterBridgePairing,
        lastRoute: AgentMeterBridgeRoute?,
        prefersTailscale: Bool,
        timeout: TimeInterval = 8)
        async throws -> (snapshot: AgentMeterPhoneSnapshot, route: AgentMeterBridgeRoute, endpoint: NWEndpoint,
                         tailscaleHost: String?)
    {
        let tailscale = Self.endpoint(host: pairing.tailscaleHost, port: pairing.directPort)
        let homeTimeout = tailscale == nil ? timeout : min(timeout, 1.25)
        let ((snapshot, endpoint, tailscaleHost), route) = try await Self.withReachableRoute(
            lan: Self.endpoint(host: pairing.directHost, port: pairing.directPort),
            tailscale: tailscale,
            lastRoute: lastRoute,
            prefersTailscale: prefersTailscale,
            discover: {
                try await self.discoverEndpoint(
                    serviceName: pairing.serviceName, serviceType: pairing.serviceType, timeout: homeTimeout)
            },
            request: { endpoint, route in
                let response = try await self.fetchSnapshotResponse(
                    endpoint: endpoint, pairing: pairing, timeout: route == .home ? homeTimeout : min(timeout, 3))
                return (try self.decodeSnapshotData(response.body), endpoint, response.tailscaleHost)
            })
        return (snapshot, route, endpoint, tailscaleHost)
    }

    func registerPushToken(
        _ registration: AgentMeterPushRegistration, pairing: AgentMeterBridgePairing, endpoint: NWEndpoint)
        async throws
    {
        let body = try JSONEncoder().encode(registration)
        let headers = AgentMeterBridgeRequestSigner.headers(
            method: "POST", path: "/push-token", token: pairing.token, body: body)
        let request = AgentMeterBridgeHTTPRequestBuilder.authenticatedRequest(
            method: "POST", path: "/push-token", timestamp: headers.timestamp, nonce: headers.nonce,
            signature: headers.signature, deviceID: pairing.deviceID, body: body)
        _ = try await self.fetchData(endpoint: endpoint, request: request, timeout: 5)
    }

    struct NearbyMac: Identifiable, Sendable {
        let name: String
        let endpoint: NWEndpoint

        var id: NWEndpoint { self.endpoint }
    }

    func nearbyMacs() -> AsyncStream<[NearbyMac]> {
        let browser = NWBrowser(
            for: .bonjour(type: AgentMeterBridgePairing.defaultServiceType, domain: nil), using: .tcp)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            browser.browseResultsChangedHandler = { results, _ in
                let devices = results.compactMap { result -> NearbyMac? in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return NearbyMac(name: name, endpoint: result.endpoint)
                }
                continuation.yield(devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { continuation.finish() }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: self.queue)
        }
    }

    static func manualPairingEndpoint(_ address: String) -> NWEndpoint? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: "http://\(trimmed)"),
              let rawHost = components.host, !rawHost.isEmpty,
              rawHost.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !trimmed.hasSuffix(":"),
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let port = UInt16(exactly: components.port ?? 60975)
        else { return nil }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast()) : rawHost
        return Self.endpoint(host: host, port: port)
    }

    func completeCodePairing(endpoint: NWEndpoint, code: String, timeout: TimeInterval = 8)
        async throws -> AgentMeterBridgePairing
    {
        struct Start: Decodable { let invitation: URL }
        let data = try await self.fetchData(
            endpoint: endpoint, request: AgentMeterBridgeHTTPRequestBuilder.pairingRequest("/pair/start"),
            timeout: timeout)
        let start = try JSONDecoder().decode(Start.self, from: data)
        guard let invitation = AgentMeterBridgePairingInvitation(url: start.invitation), invitation.usesOneTimeCode else {
            throw AgentMeterBridgeError.badResponse
        }
        return try await self.exchangeCode(endpoint: endpoint, invitation: invitation, code: code, timeout: timeout)
    }

    private func exchangeCode(
        endpoint: NWEndpoint, invitation: AgentMeterBridgePairingInvitation, code: String, timeout: TimeInterval)
        async throws -> AgentMeterBridgePairing
    {
        struct Reply: Decodable {
            let attempt: String
            let share: String
        }
        guard AgentMeterPairingCodeExchange.isValidCode(code) else {
            throw AgentMeterBridgeError.pairingCodeMismatch
        }
        let session = invitation.sessionID
        let exchange = try AgentMeterPairingCodeExchange(code: code, session: session, phone: true)
        let request = AgentMeterBridgeHTTPRequestBuilder.pairingRequest("/pair/exchange", [
            URLQueryItem(name: "session", value: session),
            URLQueryItem(name: "share", value: exchange.share.agentMeterBase64URLEncodedString()),
        ])
        let reply = try JSONDecoder().decode(Reply.self, from: await self.fetchData(
            endpoint: endpoint, request: request, timeout: timeout))
        guard let share = Data(agentMeterBase64URL: reply.share) else { throw AgentMeterBridgeError.badResponse }
        let key = try exchange.key(peerShare: share)
        let context = AgentMeterPairingCodeExchange.context(session: session, attempt: reply.attempt)
        let proof = AgentMeterPairingCodeExchange.proof(key: key, context: context)
        let finish = AgentMeterBridgeHTTPRequestBuilder.pairingRequest("/pair/finish", [
            URLQueryItem(name: "session", value: session),
            URLQueryItem(name: "attempt", value: reply.attempt),
            URLQueryItem(name: "proof", value: proof.agentMeterBase64URLEncodedString()),
        ])
        let payloadKey = AgentMeterPairingCodeExchange.derive(key, purpose: "payload", context: context)
        do {
            let data = try await self.finishPairing(endpoint: endpoint, request: finish, timeout: timeout)
            return try Self.decodePairing(data, session: session, payloadKey: payloadKey, context: context)
        } catch AgentMeterBridgeError.pairingCodeMismatch {
            throw AgentMeterBridgeError.pairingCodeMismatch
        } catch {
            try Task.checkCancellation()
            throw AgentMeterBridgeError.pairingDidNotFinish
        }
    }

    func completePairing(
        invitation: AgentMeterBridgePairingInvitation,
        code rawCode: String,
        timeout: TimeInterval = 8)
        async throws -> AgentMeterBridgePairing
    {
        let code = invitation.usesOneTimeCode ? rawCode : AgentMeterBridgePairingCrypto.normalizedCode(rawCode)
        if !invitation.usesOneTimeCode, code.count != AgentMeterBridgePairingCrypto.pairingCodeLength {
            throw AgentMeterBridgeError.pairingCodeMismatch
        }
        let homeTimeout = invitation.tailscaleHost == nil ? timeout : min(timeout, 2)
        let (pairing, _) = try await Self.withReachableRoute(
            lan: Self.endpoint(host: invitation.directHost, port: invitation.directPort),
            tailscale: Self.endpoint(host: invitation.tailscaleHost, port: invitation.directPort),
            discover: {
                try await self.discoverEndpoint(
                    serviceName: invitation.serviceName, serviceType: invitation.serviceType, timeout: homeTimeout)
            },
            request: { endpoint, route in
                let timeout = route == .home ? homeTimeout : timeout
                if invitation.usesOneTimeCode {
                    return try await self.exchangeCode(endpoint: endpoint, invitation: invitation, code: code, timeout: timeout)
                }
                return try await self.completePairing(
                    endpoint: endpoint, invitation: invitation, code: code, timeout: timeout)
            })
        return pairing
    }

    static func withReachableRoute<Value>(
        lan: NWEndpoint?,
        tailscale: NWEndpoint?,
        lastRoute: AgentMeterBridgeRoute? = nil,
        prefersTailscale: Bool = false,
        discover: () async throws -> NWEndpoint,
        request: (NWEndpoint, AgentMeterBridgeRoute) async throws -> Value)
        async throws -> (Value, AgentMeterBridgeRoute)
    {
        var responseError: Error?
        func attempt(_ endpoint: NWEndpoint, route: AgentMeterBridgeRoute) async throws -> Value? {
            try Task.checkCancellation()
            do {
                return try await request(endpoint, route)
            } catch {
                try Task.checkCancellation()
                switch error {
                case AgentMeterBridgeError.connectionFailed:
                    break
                case AgentMeterBridgeError.unauthorized:
                    responseError = error
                case AgentMeterBridgeError.badResponse:
                    if responseError == nil { responseError = error }
                default:
                    throw error
                }
                return nil
            }
        }

        try Task.checkCancellation()
        let tailscaleFirst = prefersTailscale || lastRoute == .tailscale
        if tailscaleFirst, let tailscale, let value = try await attempt(tailscale, route: .tailscale) {
            return (value, .tailscale)
        }
        if let lan, let value = try await attempt(lan, route: .home) {
            return (value, .home)
        }
        if !tailscaleFirst, let tailscale, let value = try await attempt(tailscale, route: .tailscale) {
            return (value, .tailscale)
        }
        if !prefersTailscale {
            let bonjour: NWEndpoint?
            do {
                bonjour = try await discover()
            } catch {
                try Task.checkCancellation()
                bonjour = nil
            }
            if let bonjour, bonjour != lan, let value = try await attempt(bonjour, route: .home) {
                return (value, .home)
            }
        }
        throw responseError ?? AgentMeterBridgeError.unreachable
    }

    private static func endpoint(host: String?, port: UInt16?) -> NWEndpoint? {
        guard let host, let port, port != 0, let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: endpointPort)
    }

    private func decodeSnapshotData(_ data: Data) throws -> AgentMeterPhoneSnapshot {
        guard !AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(data) else {
            throw AgentMeterBridgeError.snapshotRejected
        }
        return try AgentMeterPhoneSnapshotStore.decoder.decode(AgentMeterPhoneSnapshot.self, from: data)
    }

    private func discoverEndpoint(serviceName: String, serviceType: String, timeout: TimeInterval) async throws
        -> NWEndpoint
    {
        let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: .tcp)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let box = AgentMeterBridgeDiscoveryBox(continuation: continuation)
                box.browser = browser
                browser.browseResultsChangedHandler = { results, _ in
                    guard let endpoint = results.map(\.endpoint).first(where: {
                        if case let .service(name, _, _, _) = $0 { return name == serviceName }
                        return false
                    }) else { return }
                    box.succeed(endpoint)
                }
                browser.stateUpdateHandler = { state in
                    switch state {
                    case .failed, .cancelled: box.fail(.connectionFailed)
                    default: break
                    }
                }
                let deadline = DispatchWorkItem { box.fail(.discoveryTimedOut) }
                box.timeout = deadline
                self.queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
                browser.start(queue: self.queue)
            }
        } onCancel: {
            browser.cancel()
        }
    }

    private func fetchSnapshotResponse(endpoint: NWEndpoint, pairing: AgentMeterBridgePairing, timeout: TimeInterval)
        async throws -> AgentMeterBridgeResponse
    {
        let headers = AgentMeterBridgeRequestSigner.headers(
            method: "GET",
            path: "/snapshot",
            token: pairing.token)
        let request = AgentMeterBridgeHTTPRequestBuilder.snapshotRequest(
            timestamp: headers.timestamp,
            nonce: headers.nonce,
            signature: headers.signature,
            deviceID: pairing.deviceID)
        return try await self.fetchResponse(endpoint: endpoint, request: request, timeout: timeout)
    }

    private func completePairing(
        endpoint: NWEndpoint,
        invitation: AgentMeterBridgePairingInvitation,
        code: String,
        timeout: TimeInterval)
        async throws -> AgentMeterBridgePairing
    {
        guard let macPublicKeyData = Data(agentMeterBase64URL: invitation.macPublicKey) else {
            throw AgentMeterBridgeError.badResponse
        }
        let privateKey = Curve25519.KeyAgreement.PrivateKey()
        let clientPublicKey = privateKey.publicKey.rawRepresentation.agentMeterBase64URLEncodedString()
        let macPublicKey: Curve25519.KeyAgreement.PublicKey
        do {
            macPublicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: macPublicKeyData)
        } catch {
            throw AgentMeterBridgeError.badResponse
        }
        let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: macPublicKey)
        let context = AgentMeterBridgePairingCrypto.context(
            sessionID: invitation.sessionID,
            macPublicKey: invitation.macPublicKey,
            clientPublicKey: clientPublicKey)
        let proofKey = AgentMeterBridgePairingCrypto.derivedKey(
            from: sharedSecret,
            purpose: "proof",
            context: context)
        let proof = AgentMeterBridgePairingCrypto.proof(code: code, key: proofKey, context: context)
        let request = AgentMeterBridgeHTTPRequestBuilder.pairingFinishRequest(
            sessionID: invitation.sessionID,
            clientPublicKey: clientPublicKey,
            proof: proof)
        let data = try await self.finishPairing(endpoint: endpoint, request: request, timeout: timeout)
        let payloadKey = AgentMeterBridgePairingCrypto.derivedKey(
            from: sharedSecret, purpose: "payload", context: context)
        return try Self.decodePairing(data, session: invitation.sessionID, payloadKey: payloadKey, context: context)
    }

    private func finishPairing(endpoint: NWEndpoint, request: String, timeout: TimeInterval) async throws -> Data {
        do {
            return try await self.fetchData(endpoint: endpoint, request: request, timeout: timeout)
        } catch AgentMeterBridgeError.unauthorized {
            throw AgentMeterBridgeError.pairingCodeMismatch
        }
    }

    private static func decodePairing(_ data: Data, session: String, payloadKey: SymmetricKey, context: Data)
        throws -> AgentMeterBridgePairing
    {
        let response = try JSONDecoder().decode(PairingResponse.self, from: data)
        guard response.schemaVersion == 1,
              response.sessionID == session,
              let sealedData = Data(agentMeterBase64URL: response.encryptedPayload)
        else {
            throw AgentMeterBridgeError.badResponse
        }
        let sealedBox = try ChaChaPoly.SealedBox(combined: sealedData)
        let payloadData = try ChaChaPoly.open(sealedBox, using: payloadKey, authenticating: context)
        let payload = try JSONDecoder().decode(PairingPayload.self, from: payloadData)
        guard payload.schemaVersion == 1,
              payload.deviceID == response.deviceID
        else {
            throw AgentMeterBridgeError.badResponse
        }
        guard let pairing = AgentMeterBridgePairing(
            serviceName: payload.serviceName,
            serviceType: payload.serviceType,
            token: payload.token,
            deviceID: payload.deviceID,
            directHost: payload.directHost,
            tailscaleHost: payload.tailscaleHost,
            directPort: payload.directPort)
        else {
            throw AgentMeterBridgeError.badResponse
        }
        return pairing
    }

    private func fetchData(endpoint: NWEndpoint, request: String, timeout: TimeInterval) async throws -> Data {
        try await self.fetchResponse(endpoint: endpoint, request: request, timeout: timeout).body
    }

    private func fetchResponse(endpoint: NWEndpoint, request: String, timeout: TimeInterval)
        async throws -> AgentMeterBridgeResponse
    {
        let connection = NWConnection(to: endpoint, using: .tcp)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let box = AgentMeterBridgeConnectionBox(
                    continuation: continuation, isPairing: request.hasPrefix("GET /pair/"))
                box.connection = connection
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if error != nil {
                                box.fail(.connectionFailed)
                            } else {
                                box.receive()
                            }
                        })
                    case .failed, .cancelled:
                        box.fail(.connectionFailed)
                    case .setup, .preparing, .waiting:
                        break
                    @unknown default:
                        break
                    }
                }
                box.timeout = DispatchWorkItem {
                    box.fail(.connectionFailed)
                }
                self.queue.asyncAfter(deadline: .now() + timeout, execute: box.timeout!)
                connection.start(queue: self.queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }
}

private final class AgentMeterBridgeDiscoveryBox: @unchecked Sendable {
    var browser: NWBrowser?
    var timeout: DispatchWorkItem?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NWEndpoint, Error>?

    init(continuation: CheckedContinuation<NWEndpoint, Error>) {
        self.continuation = continuation
    }

    func succeed(_ endpoint: NWEndpoint) {
        self.complete {
            $0.resume(returning: endpoint)
        }
    }

    func fail(_ error: AgentMeterBridgeError) {
        self.complete {
            $0.resume(throwing: error)
        }
    }

    private func complete(_ resume: (CheckedContinuation<NWEndpoint, Error>) -> Void) {
        self.lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.lock.unlock()
        guard let continuation else { return }
        self.timeout?.cancel()
        self.browser?.cancel()
        resume(continuation)
    }
}

enum AgentMeterBridgeHTTPRequestBuilder {
    static func snapshotRequest(
        timestamp: String,
        nonce: String,
        signature: String,
        deviceID: String?)
        -> String
    {
        self.authenticatedRequest(
            method: "GET", path: "/snapshot", timestamp: timestamp, nonce: nonce, signature: signature, deviceID: deviceID)
    }

    static func authenticatedRequest(
        method: String, path: String, timestamp: String, nonce: String, signature: String, deviceID: String?,
        body: Data? = nil)
        -> String
    {
        var lines = [
            "\(method) \(path) HTTP/1.1",
            "Host: agentmeter.local",
            "X-AgentMeter-Bridge-Timestamp: \(timestamp)",
            "X-AgentMeter-Bridge-Nonce: \(nonce)",
            "X-AgentMeter-Bridge-Signature: \(signature)",
        ]
        if let deviceID {
            lines.append("X-AgentMeter-Bridge-Device: \(deviceID)")
        }
        if let body {
            lines.append("Content-Type: application/json")
            lines.append("Content-Length: \(body.count)")
        }
        lines.append("Connection: close")
        lines.append("")
        lines.append(body.map { String(decoding: $0, as: UTF8.self) } ?? "")
        return lines.joined(separator: "\r\n")
    }

    static func pairingFinishRequest(sessionID: String, clientPublicKey: String, proof: String) -> String {
        self.pairingRequest("/pair/finish", [
            URLQueryItem(name: "session", value: sessionID),
            URLQueryItem(name: "clientKey", value: clientPublicKey),
            URLQueryItem(name: "proof", value: proof),
        ])
    }

    static func pairingRequest(_ path: String, _ query: [URLQueryItem] = []) -> String {
        var components = URLComponents()
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        let target = components.string ?? path
        let lines = [
            "GET \(target) HTTP/1.1",
            "Host: agentmeter.local",
            "Connection: close",
            "",
            "",
        ]
        return lines.joined(separator: "\r\n")
    }
}

private final class AgentMeterBridgeConnectionBox: @unchecked Sendable {
    var connection: NWConnection?
    var timeout: DispatchWorkItem?
    private let lock = NSLock()
    private var buffer = Data()
    private var continuation: CheckedContinuation<AgentMeterBridgeResponse, Error>?
    private let isPairing: Bool

    init(continuation: CheckedContinuation<AgentMeterBridgeResponse, Error>, isPairing: Bool) {
        self.continuation = continuation
        self.isPairing = isPairing
    }

    func receive() {
        self.connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            if let response = Self.responsePayloadIfComplete(self.buffer, isPairing: self.isPairing) {
                switch response {
                case let .response(response):
                    self.complete { $0.resume(returning: response) }
                case let .error(error):
                    self.fail(error)
                }
                return
            }
            if error != nil || isComplete {
                self.fail(.badResponse)
                return
            }
            self.receive()
        }
    }

    func fail(_ error: AgentMeterBridgeError) {
        self.complete {
            $0.resume(throwing: error)
        }
    }

    private func complete(_ resume: (CheckedContinuation<AgentMeterBridgeResponse, Error>) -> Void) {
        self.lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.lock.unlock()
        guard let continuation else { return }
        self.timeout?.cancel()
        self.connection?.cancel()
        resume(continuation)
    }

    private static func responsePayloadIfComplete(_ data: Data, isPairing: Bool) -> AgentMeterBridgeHTTPPayload? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator),
              let headerText = String(
                  data: data[..<headerRange.lowerBound],
                  encoding: .utf8)
        else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let status = lines.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
            return .error(.badResponse)
        }
        let bodyStart = headerRange.upperBound
        let contentLength = lines.compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].lowercased() == "content-length"
            else {
                return nil
            }
            return Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
        }.first
        guard let contentLength, contentLength >= 0,
              data.count - bodyStart >= contentLength
        else {
            return nil
        }
        if status == 200 {
            let host = lines.lazy.compactMap { line -> String? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "x-agentmeter-tailscale-host" else { return nil }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                guard let address = IPv4Address(value), (64...127).contains(address.rawValue[1]),
                      address.rawValue[0] == 100 else { return nil }
                return value
            }.first
            return .response(.init(body: data[bodyStart..<(bodyStart + contentLength)], tailscaleHost: host))
        }
        if status == 401 {
            return .error(.unauthorized)
        }
        if status == 404, isPairing { return .error(.pairingUnavailable) }
        return .error(.badResponse)
    }
}

private struct AgentMeterBridgeResponse: Sendable {
    let body: Data
    let tailscaleHost: String?
}

private enum AgentMeterBridgeHTTPPayload {
    case response(AgentMeterBridgeResponse)
    case error(AgentMeterBridgeError)
}

enum AgentMeterBridgePairingCrypto {
    static let pairingCodeLength = 12
    private static let pairingCodeAlphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    static func context(sessionID: String, macPublicKey: String, clientPublicKey: String) -> Data {
        Data("AgentMeter Pairing v1\n\(sessionID)\n\(macPublicKey)\n\(clientPublicKey)".utf8)
    }

    static func derivedKey(from sharedSecret: SharedSecret, purpose: String, context: Data) -> SymmetricKey {
        sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("AgentMeter Pairing \(purpose) v1".utf8),
            sharedInfo: context,
            outputByteCount: 32)
    }

    static func proof(code: String, key: SymmetricKey, context: Data) -> String {
        var message = Data("finish\n".utf8)
        message.append(context)
        message.append(Data("\n\(Self.normalizedCode(code))".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return Data(mac).agentMeterBase64URLEncodedString()
    }

    static func normalizedCode(_ raw: String) -> String {
        raw.uppercased().filter { character in
            Self.pairingCodeAlphabet.contains(character)
        }
    }
}

private enum AgentMeterBridgeRequestSigner {
    static func headers(method: String, path: String, token: String, body: Data? = nil)
        -> (timestamp: String, nonce: String, signature: String)
    {
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let nonce = self.nonce()
        let signature = self.signature(
            method: method,
            path: path,
            timestamp: timestamp,
            nonce: nonce,
            token: token,
            body: body)
        return (timestamp, nonce, signature)
    }

    private static func signature(
        method: String,
        path: String,
        timestamp: String,
        nonce: String,
        token: String,
        body: Data?)
        -> String
    {
        let key = SymmetricKey(data: Data(token.utf8))
        var message = "\(method.uppercased())\n\(path)\n\(timestamp)\n\(nonce)"
        if let body {
            message += "\n" + Data(SHA256.hash(data: body)).base64EncodedString()
        }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    private static func nonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))\(Int(Date().timeIntervalSince1970))"
    }
}

private extension Data {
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
