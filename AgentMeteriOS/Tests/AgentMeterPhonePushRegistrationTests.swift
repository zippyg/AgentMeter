import Foundation
import XCTest

final class AgentMeterPhonePushRegistrationTests: XCTestCase {
    func testEnvironmentSelection() throws {
        func profile(_ environment: String) throws -> Data {
            let xml = try PropertyListSerialization.data(
                fromPropertyList: ["Entitlements": ["aps-environment": environment]],
                format: .xml, options: 0)
            return Data([0x30, 0x80]) + xml + Data([0x00, 0x00])
        }
        XCTAssertEqual(AgentMeterPushRegistration.Environment.select(profile: nil), .production)
        XCTAssertEqual(AgentMeterPushRegistration.Environment.select(profile: try profile("production")), .production)
        XCTAssertEqual(AgentMeterPushRegistration.Environment.select(profile: try profile("development")), .sandbox)
        XCTAssertEqual(AgentMeterPushRegistration.Environment.select(profile: Data()), .sandbox)
        #if targetEnvironment(simulator)
        XCTAssertEqual(AgentMeterPushRegistration.Environment.current, .sandbox)
        #endif
    }

    func testRegistrationReceiptExpiresAfterOneDayAndLegacyReceiptNeedsRenewal() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fingerprint = "registration"
        defaults.set(fingerprint, forKey: AgentMeterPushRegistration.receiptKey)
        XCTAssertFalse(AgentMeterPushRegistration.isConfirmed(fingerprint, defaults: defaults, now: now))
        AgentMeterPushRegistration.confirm(fingerprint, defaults: defaults, now: now)
        let lastValid = now.addingTimeInterval(86_399)
        XCTAssertTrue(AgentMeterPushRegistration.isConfirmed(fingerprint, defaults: defaults, now: lastValid))
        XCTAssertFalse(AgentMeterPushRegistration.isConfirmed("changed", defaults: defaults, now: lastValid))
        let expired = now.addingTimeInterval(86_400)
        XCTAssertFalse(AgentMeterPushRegistration.isConfirmed(fingerprint, defaults: defaults, now: expired))
        AgentMeterPushRegistration.confirm(fingerprint, defaults: defaults, now: expired)
        XCTAssertTrue(AgentMeterPushRegistration.isConfirmed(fingerprint, defaults: defaults, now: expired))
    }

    func testRegistrationReceiptChangesWithTokenEnvironmentOrPairing() throws {
        func pairing(_ character: Character) throws -> AgentMeterBridgePairing {
            try XCTUnwrap(AgentMeterBridgePairing(serviceName: "Mac", token: String(repeating: character, count: 32)))
        }
        let mac = try pairing("a")
        let sandbox = AgentMeterPushRegistration(token: "aa", environment: .sandbox)
        let production = AgentMeterPushRegistration(token: "aa", environment: .production)
        XCTAssertEqual(sandbox.receipt(pairing: mac), sandbox.receipt(pairing: mac))
        XCTAssertNotEqual(sandbox.receipt(pairing: mac), production.receipt(pairing: mac))
        XCTAssertNotEqual(sandbox.receipt(pairing: mac), sandbox.receipt(pairing: try pairing("b")))
        XCTAssertNotEqual(sandbox.receipt(pairing: mac),
                          AgentMeterPushRegistration(token: "bb", environment: .sandbox).receipt(pairing: mac))
    }
}
