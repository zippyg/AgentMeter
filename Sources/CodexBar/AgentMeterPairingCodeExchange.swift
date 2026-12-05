// SPAKE2 is only exposed by this internal target. Both builds pin swift-crypto to an exact version.
import CCryptoBoringSSL
import CryptoKit
import Foundation

// BoringSSL's SPAKE2 exchange makes each peer commit to one code guess before
// receiving key confirmation. X25519 plus a code HMAC alone lets a fake Mac
// test a captured phone proof against every possible code.
final class AgentMeterPairingCodeExchange {
    enum Failure: Error { case invalidExchange }

    private let exchange: OpaquePointer
    let share: Data

    static func isValidCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48 ... 57).contains($0) }
    }

    init(code: String, session: String, phone: Bool) throws {
        let phoneName = Array("AgentMeter phone \(session)".utf8)
        let macName = Array("AgentMeter Mac \(session)".utf8)
        let ownName = phone ? phoneName : macName
        let peerName = phone ? macName : phoneName
        guard let exchange = CCryptoBoringSSL_SPAKE2_CTX_new(
            phone ? spake2_role_alice : spake2_role_bob, ownName, ownName.count, peerName, peerName.count)
        else { throw Failure.invalidExchange }
        let password = Array(code.utf8)
        var share = [UInt8](repeating: 0, count: 32)
        var size = 0
        guard CCryptoBoringSSL_SPAKE2_generate_msg(exchange, &share, &size, share.count, password, password.count) == 1,
              size == share.count
        else {
            CCryptoBoringSSL_SPAKE2_CTX_free(exchange)
            throw Failure.invalidExchange
        }
        self.exchange = exchange
        self.share = Data(share)
    }

    deinit { CCryptoBoringSSL_SPAKE2_CTX_free(self.exchange) }

    func key(peerShare: Data) throws -> SymmetricKey {
        var key = [UInt8](repeating: 0, count: 64)
        var size = 0
        guard peerShare.count == 32,
              CCryptoBoringSSL_SPAKE2_process_msg(
                  self.exchange, &key, &size, key.count, Array(peerShare), peerShare.count) == 1,
              size == key.count
        else { throw Failure.invalidExchange }
        return SymmetricKey(data: key)
    }

    static func context(session: String, attempt: String) -> Data {
        Data("AgentMeter Pairing Code v1\n\(session)\n\(attempt)".utf8)
    }

    static func derive(_ key: SymmetricKey, purpose: String, context: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key, salt: Data(purpose.utf8), info: context, outputByteCount: 32)
    }

    static func proof(key: SymmetricKey, context: Data) -> Data {
        let confirmation = self.derive(key, purpose: "phone confirmation", context: context)
        return Data(HMAC<SHA256>.authenticationCode(for: context, using: confirmation))
    }
}
