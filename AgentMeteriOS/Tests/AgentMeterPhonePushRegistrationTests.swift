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
