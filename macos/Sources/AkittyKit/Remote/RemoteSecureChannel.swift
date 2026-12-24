import CryptoKit
import Foundation

/// The secret in the QR code. The phone keeps it in the URL fragment and never sends it, so
/// Cloudflare sees only values derived from it.
struct RemoteSecret {
    static let byteCount = 32
    private static let label = "akitty-remote v1 "

    private let key: SymmetricKey

    init?(_ bytes: Data) {
        guard bytes.count == Self.byteCount else { return nil }
        key = SymmetricKey(data: bytes)
    }

    /// The single-use value the phone posts to `/pair`.
    var pairingToken: String {
        derive(salt: Data(), info: "pair").withUnsafeBytes { RemotePairing.base64url(Data($0)) }
    }

    /// Keys for one socket. The Mac's fresh nonce makes a recorded connection useless later.
    func channel(phoneNonce: Data, macNonce: Data) -> RemoteSecureChannel {
        let salt = phoneNonce + macNonce
        return RemoteSecureChannel(sendKey: derive(salt: salt, info: "mac-to-phone"),
                                   receiveKey: derive(salt: salt, info: "phone-to-mac"))
    }

    private func derive(salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data((Self.label + info).utf8),
                               outputByteCount: 32)
    }
}

/// AES-256-GCM for one WebSocket. Frames carry no counter: each side counts its own, so a
/// dropped, repeated or reordered frame fails to open.
final class RemoteSecureChannel {
    static let tagBytes = 16

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    func seal(_ message: Data) -> Data? {
        guard let nonce = Self.nonce(sent), let box = try? AES.GCM.seal(message, using: sendKey, nonce: nonce) else {
            return nil
        }
        sent += 1
        return box.ciphertext + box.tag
    }

    func open(_ frame: Data) -> Data? {
        guard frame.count >= Self.tagBytes, let nonce = Self.nonce(received),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: frame.dropLast(Self.tagBytes),
                                               tag: frame.suffix(Self.tagBytes)),
              let message = try? AES.GCM.open(box, using: receiveKey) else { return nil }
        received += 1
        return message
    }

    private static func nonce(_ counter: UInt64) -> AES.GCM.Nonce? {
        guard counter < .max else { return nil }
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try? AES.GCM.Nonce(data: bytes)
    }
}
