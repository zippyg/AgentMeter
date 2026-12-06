import CodexBarCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct AgentMeterPushDevice: Codable, Equatable, Sendable {
    enum Environment: String, Codable, Sendable {
        case production, sandbox

        var host: String {
            self == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        }
    }

    let token: String
    let environment: Environment

    var isValid: Bool {
        let bytes = self.token.utf8
        return (2...512).contains(bytes.count) && bytes.count.isMultiple(of: 2)
            && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

#if canImport(CryptoKit)
actor AgentMeterPushSender {
    static let shared = AgentMeterPushSender()
    static let teamID = "C8596ZA4MH"
    static let topic = "com.saintyhird.agentmeter"
    static let lastResultKey = "agentmeter.bridge.lastPushResult"

    private static let keyReference = AgentMeterCredentialReference(account: "push.apns", label: "AgentMeter Apple push key")
    private let credentials: any AgentMeterCredentialStoring
    private let transmit: @Sendable (URLRequest) async throws -> (Data, Int)
    private let logger = CodexBarLog.logger(LogCategories.notifications)
    private var cachedJWT: (value: String, issuedAt: Date)?
    private struct AlertKey: Hashable {
        let kind: String
        let title: String
    }
    private var lastSent: [AlertKey: ContinuousClock.Instant] = [:]

    init(
        credentials: any AgentMeterCredentialStoring = AgentMeterKeychainCredentialStore(),
        transmit: @escaping @Sendable (URLRequest) async throws -> (Data, Int) = { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        })
    {
        self.credentials = credentials
        self.transmit = transmit
    }

    struct Key: Codable {
        let id: String
        let team: String
        let pem: String
    }

    enum KeyError: Error {
        case invalidIdentifier
    }

    func keyAdded() -> Bool {
        (try? self.loadKey()) != nil
    }

    func saveKey(pem: String, id: String, team: String) throws {
        guard [id, team].allSatisfy({ value in
            value.utf8.count == 10 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
        }) else { throw KeyError.invalidIdentifier }
        _ = try P256.Signing.PrivateKey(pemRepresentation: pem)
        let key = Key(id: id, team: team, pem: pem)
        let encoded = try JSONEncoder().encode(key)
        try self.credentials.store(String(decoding: encoded, as: UTF8.self), for: Self.keyReference)
        self.cachedJWT = nil
    }

    private func loadKey() throws -> Key? {
        guard let stored = try self.credentials.load(reference: Self.keyReference) else { return nil }
        return try JSONDecoder().decode(Key.self, from: Data(stored.utf8))
    }

    static func makeJWT(key: Key, now: Date) throws -> String {
        let encoder = JSONEncoder()
        let header = try encoder.encode(["alg": "ES256", "kid": key.id])
        struct Claims: Encodable {
            let iss: String
            let iat: Int
        }
        let claims = try encoder.encode(Claims(iss: key.team, iat: Int(now.timeIntervalSince1970)))
        let unsigned = "\(Self.base64URL(header)).\(Self.base64URL(claims))"
        let privateKey = try P256.Signing.PrivateKey(pemRepresentation: key.pem)
        let signature = try privateKey.signature(for: Data(unsigned.utf8))
        return "\(unsigned).\(Self.base64URL(signature.rawRepresentation))"
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func authorization(now: Date) throws -> String? {
        if let cachedJWT, (0..<50 * 60).contains(now.timeIntervalSince(cachedJWT.issuedAt)) {
            return cachedJWT.value
        }
        guard let key = try self.loadKey() else { return nil }
        let jwt = try Self.makeJWT(key: key, now: now)
        self.cachedJWT = (jwt, now)
        return jwt
    }

    static func payload(title: String, body: String, sound: Bool) -> Data? {
        func safeText(_ text: String, fallback: String) -> String {
            guard !text.contains("@"), !AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(Data(text.utf8)) else {
                return fallback
            }
            return text
        }

        var aps: [String: Any] = ["alert": [
            "title": safeText(title, fallback: "AgentMeter alert"),
            "body": safeText(body, fallback: "Open AgentMeter on your Mac for details."),
        ]]
        if sound { aps["sound"] = "default" }
        guard let data = try? JSONSerialization.data(withJSONObject: ["aps": aps]),
              data.count <= 4096,
              !AgentMeterPhoneSnapshotStore.containsSensitiveMaterial(data)
        else { return nil }
        return data
    }

    func send(
        kind: String, title: String, body: String, sound: Bool = true,
        eventID: String? = nil, defaultsSuite: String? = nil, instant: ContinuousClock.Instant = .now)
        async
    {
        let defaults = defaultsSuite.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        let devices = AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults)
        let alert = AlertKey(kind: kind, title: eventID ?? title)
        guard !devices.isEmpty,
              self.lastSent[alert].map({ $0.duration(to: instant) >= .seconds(60) }) ?? true,
              let payload = Self.payload(title: title, body: body, sound: sound)
        else { return }

        let now = Date()
        do {
            guard try self.authorization(now: now) != nil else { return }
        } catch {
            self.record("Push key unavailable", defaults: defaults)
            return
        }
        self.lastSent = self.lastSent.filter { $0.value.duration(to: instant) < .seconds(60) }
        self.lastSent[alert] = instant

        for (id, device) in devices {
            guard device.isValid,
                  let url = URL(string: "https://\(device.environment.host)/3/device/\(device.token)")
            else { continue }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.setValue(Self.topic, forHTTPHeaderField: "apns-topic")
            request.setValue("alert", forHTTPHeaderField: "apns-push-type")
            request.setValue(eventID ?? kind, forHTTPHeaderField: "apns-collapse-id")
            request.setValue(String(Int(now.timeIntervalSince1970) + 3600), forHTTPHeaderField: "apns-expiration")
            for attempt in 0...1 {
                guard AgentMeterBridgeRuntimeStore.pushDevices(defaults: defaults)[id] == device else { break }
                let jwt: String
                do {
                    guard let authorization = try self.authorization(now: Date()) else { return }
                    jwt = authorization
                } catch {
                    self.record("Push key unavailable", defaults: defaults)
                    return
                }
                request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
                do {
                    let (data, status) = try await self.transmit(request)
                    struct Failure: Decodable { let reason: String }
                    let reason = (try? JSONDecoder().decode(Failure.self, from: data))?.reason
                    if status == 403, reason == "ExpiredProviderToken" || reason == "InvalidProviderToken" {
                        if self.cachedJWT?.value == jwt { self.cachedJWT = nil }
                        if attempt == 0 { continue }
                    }
                    self.handleResponse(reason: reason, status: status, id: id, device: device, defaults: defaults)
                } catch {
                    self.record("APNs transport failed", defaults: defaults)
                }
                break
            }
        }
    }

    private func handleResponse(
        reason: String?, status: Int, id: String, device: AgentMeterPushDevice, defaults: UserDefaults)
    {
        if status == 200 {
            defaults.set("Accepted by APNs", forKey: Self.lastResultKey)
            return
        }
        if status == 410 || reason == "BadDeviceToken" {
            AgentMeterBridgeRuntimeStore.updatePushDevices(defaults: defaults) { devices in
                if devices[id] == device { devices[id] = nil }
            }
        }
        // Only known APNs reasons may enter status text or logs.
        let safeReasons: Set<String> = [
            "BadCollapseId", "BadDeviceToken", "BadExpirationDate", "BadMessageId", "BadPriority", "BadTopic",
            "DeviceTokenNotForTopic", "DuplicateHeaders", "IdleTimeout", "MissingDeviceToken", "MissingTopic",
            "PayloadEmpty", "TopicDisallowed", "BadCertificate", "BadCertificateEnvironment", "ExpiredProviderToken",
            "Forbidden", "InvalidProviderToken", "MissingProviderToken", "BadPath", "MethodNotAllowed", "Unregistered",
            "PayloadTooLarge", "TooManyProviderTokenUpdates", "TooManyRequests", "InternalServerError",
            "ServiceUnavailable", "Shutdown", "BadPushType",
        ]
        let safeReason = reason.flatMap { safeReasons.contains($0) ? $0 : nil } ?? "Unknown reason"
        self.record("APNs \(status) \(safeReason)", defaults: defaults)
    }

    private func record(_ result: String, defaults: UserDefaults) {
        defaults.set(result, forKey: Self.lastResultKey)
        self.logger.warning(result)
    }
}
#endif
