import CryptoKit
import UIKit
import UserNotifications

struct AgentMeterPushRegistration: Encodable {
    static let receiptKey = "agentmeter.bridge.confirmedPushRegistration"

    private struct Receipt: Codable {
        let fingerprint: String
        let confirmedAt: Date
    }

    enum Environment: String, Encodable {
        case production, sandbox

        static var current: Self {
            #if targetEnvironment(simulator)
            return .sandbox
            #else
            let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").map {
                (try? Data(contentsOf: $0)) ?? Data()
            }
            return self.select(profile: profile)
            #endif
        }

        static func select(profile: Data?) -> Self {
            guard let profile else { return .production }
            // The provisioning profile's CMS envelope contains the signed XML property list.
            guard let start = profile.range(of: Data("<?xml".utf8)),
                  let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
                  let plist = try? PropertyListSerialization.propertyList(
                      from: profile[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
                  let entitlements = plist["Entitlements"] as? [String: Any],
                  entitlements["aps-environment"] as? String == "production"
            else { return .sandbox }
            return .production
        }
    }

    let token: String
    let environment: Environment
    var installationID: UUID?

    static func isConfirmed(_ fingerprint: String, defaults: UserDefaults, now: Date = .now) -> Bool {
        guard let data = defaults.data(forKey: Self.receiptKey),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.fingerprint == fingerprint
        else { return false }
        return (0..<24 * 60 * 60).contains(now.timeIntervalSince(receipt.confirmedAt))
    }

    static func confirm(_ fingerprint: String, defaults: UserDefaults, now: Date = .now) {
        let receipt = Receipt(fingerprint: fingerprint, confirmedAt: now)
        defaults.set(try? JSONEncoder().encode(receipt), forKey: Self.receiptKey)
    }

    func receipt(pairing: AgentMeterBridgePairing) -> String {
        let identity = pairing.deviceID ?? self.installationID?.uuidString ?? ""
        let value = "\(pairing.token)\n\(identity)\n\(self.environment.rawValue)\n\(self.token)"
        return Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }
}

@MainActor
enum AgentMeterPhonePushRegistration {
    private(set) static var current: AgentMeterPushRegistration?
    private static var requestingPermission = false

    static func requestPermission() {
        guard !self.requestingPermission else { return }
        self.requestingPermission = true
        Task {
            defer { self.requestingPermission = false }
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else {
                self.current = nil
                return
            }
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    static func received(_ deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        let key = "agentmeter.bridge.pushInstallationID"
        let installationID = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(installationID.uuidString, forKey: key)
        self.current = AgentMeterPushRegistration(
            token: token, environment: .current, installationID: installationID)
    }
}
