import CryptoKit
import Foundation
import XCTest
@testable import AkittyKit

/// The phone's half of the encrypted protocol, derived here on its own so a mistake in the app's
/// key schedule cannot cancel itself out.
enum RemoteTestPhone {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fragments: [String: String] = [:]

    /// The value the phone posts to `/pair` for a QR fragment.
    static func pairingToken(_ fragment: String) throws -> String {
        base64url(derive(try bytes(fragment), salt: Data(), "pair"))
    }

    /// Later sockets opened with this cookie encrypt with the fragment's secret.
    static func remember(cookie: String, fragment: String) {
        lock.lock(); defer { lock.unlock() }
        fragments[cookie] = fragment
    }

    static func fragment(forUpgrade request: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let marker = "\(RemotePairing.cookieName)="
        guard let line = request.components(separatedBy: "\r\n").first(where: { $0.contains(marker) }),
              let cookie = line.components(separatedBy: marker).last else { return nil }
        return fragments[cookie]
    }

    static func keyMessage(nonce: String) -> Data { Data("{\"t\":\"key\",\"v\":1,\"nonce\":\"\(nonce)\"}".utf8) }

    static func makeNonce() -> String { base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }

    static func channel(fragment: String, phoneNonce: String, reply: Data) throws -> RemoteSecureChannel {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual(object["t"] as? String, "key")
        let salt = try bytes(phoneNonce) + bytes(try XCTUnwrap(object["nonce"] as? String))
        let secret = try bytes(fragment)
        return RemoteSecureChannel(sendKey: SymmetricKey(data: derive(secret, salt: salt, "phone-to-mac")),
                                   receiveKey: SymmetricKey(data: derive(secret, salt: salt, "mac-to-phone")))
    }

    /// RFC 5869 with one output block.
    private static func derive(_ secret: Data, salt: Data, _ info: String) -> Data {
        let extracted = HMAC<SHA256>.authenticationCode(for: secret, using: SymmetricKey(data: salt.isEmpty ? Data(count: 32) : salt))
        return Data(HMAC<SHA256>.authenticationCode(for: Data(("akitty-remote v1 " + info).utf8) + [1],
                                                    using: SymmetricKey(data: Data(extracted))))
    }

    static func bytes(_ text: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="))
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
