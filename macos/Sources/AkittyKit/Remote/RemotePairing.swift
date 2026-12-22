import Foundation
import CryptoKit
import Security

enum RemotePairingError: Error, Equatable {
    case randomUnavailable
}

/// One share's secrets: the QR token, redeem ticket, verification code and session cookie.
/// Not thread-safe; the owner serializes every call on its own queue.
final class RemotePairing {
    static let tokenTTL: TimeInterval = 300
    static let maxRedeemAttempts = 10
    static let ticketTTL: TimeInterval = 60
    static let sessionLifetime: TimeInterval = 3600
    static let sessionIdleLimit: TimeInterval = 300
    static let cookieName = "__Host-akitty-remote"

    enum Redeem: Equatable {
        case paired(cookie: String, ticket: String, code: String)
        case invalid
        case rateLimited
    }

    private static let secretLength = 43

    private let now: () -> Date
    private let random: (Int) -> Data
    private var tokenDigest: Data
    private var tokenExpiresAt: Date
    private var tokenRedeemed = false
    private var revoked = false
    private var attempts = 0
    private var cookieDigest: Data?
    private var ticketDigest: Data?
    private var ticketExpiresAt: Date?
    private var ticketConsumed = true
    private var codeValue: String?
    private var redeemDate: Date?
    private var lastActivity: Date?

    /// The QR token until the owner takes it once. The owner must not log it or hold it
    /// after building the QR: only its digest is needed afterwards.
    private(set) var qrToken: String?

    /// Exposes the QR token exactly once; later calls return nil.
    func takeQRToken() -> String? {
        defer { qrToken = nil }
        return qrToken
    }

    /// The current 6-digit code shown on the Mac until the user allows or denies the phone.
    var code: String? { codeValue }

    init(now: @escaping () -> Date = { Date() }, random: @escaping (Int) -> Data = RemotePairing.secureRandom) throws {
        guard let tokenBytes = Self.generate(32, using: random) else { throw RemotePairingError.randomUnavailable }
        let token = Self.base64url(tokenBytes)
        self.now = now
        self.random = random
        tokenDigest = Self.digest(token)
        tokenExpiresAt = now().addingTimeInterval(Self.tokenTTL)
        qrToken = token
    }

    func redeem(_ token: String) -> Redeem {
        let current = now()
        let valid = !revoked && !tokenRedeemed && current < tokenExpiresAt
            && token.utf8.count == Self.secretLength
            && Self.constantTimeEqual(Self.digest(token), tokenDigest)
        guard valid else {
            attempts += 1
            return attempts > Self.maxRedeemAttempts ? .rateLimited : .invalid
        }
        // Mint every secret before mutating state so a failed random draw leaves the token usable.
        guard let cookieBytes = Self.generate(32, using: random),
              let ticketBytes = Self.generate(32, using: random),
              let verification = verificationCode() else { return .invalid }
        let cookie = Self.base64url(cookieBytes)
        let ticket = Self.base64url(ticketBytes)
        tokenRedeemed = true
        qrToken = nil
        cookieDigest = Self.digest(cookie)
        ticketDigest = Self.digest(ticket)
        ticketExpiresAt = current.addingTimeInterval(Self.ticketTTL)
        ticketConsumed = false
        codeValue = verification
        redeemDate = current
        lastActivity = current
        return .paired(cookie: cookie, ticket: ticket, code: verification)
    }

    func consumeTicket(_ ticket: String) -> Bool {
        guard !revoked, let digest = ticketDigest, !ticketConsumed, let expiresAt = ticketExpiresAt else { return false }
        guard ticket.utf8.count == Self.secretLength else { return false }
        guard Self.constantTimeEqual(Self.digest(ticket), digest) else { return false }
        guard now() < expiresAt else { return false }
        ticketConsumed = true
        return true
    }

    func authenticate(cookie: String) -> Bool {
        guard !revoked, let digest = cookieDigest, let redeemedAt = redeemDate, let lastActivity else { return false }
        guard cookie.utf8.count == Self.secretLength else { return false }
        guard Self.constantTimeEqual(Self.digest(cookie), digest) else { return false }
        let current = now()
        return current < redeemedAt.addingTimeInterval(Self.sessionLifetime)
            && current < lastActivity.addingTimeInterval(Self.sessionIdleLimit)
    }

    /// Extend the idle deadline. An already expired session stays expired.
    func touch() {
        guard !revoked, let redeemedAt = redeemDate, let lastActivity else { return }
        let current = now()
        guard current < redeemedAt.addingTimeInterval(Self.sessionLifetime),
              current < lastActivity.addingTimeInterval(Self.sessionIdleLimit) else { return }
        self.lastActivity = current
    }

    func revoke() {
        revoked = true
        qrToken = nil
        cookieDigest = nil
        ticketDigest = nil
        ticketExpiresAt = nil
        ticketConsumed = true
        codeValue = nil
        redeemDate = nil
        lastActivity = nil
    }

    /// First occurrence only; a repeated cookie name makes the header ambiguous and is rejected.
    static func cookieValue(named name: String, in header: String?) -> String? {
        guard let header else { return nil }
        var found: String?
        var matches = 0
        for part in header.split(separator: ";", omittingEmptySubsequences: false) {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { continue }
            guard let equals = item.firstIndex(of: "=") else {
                if item == name { matches += 1 }
                continue
            }
            let key = item[..<equals].trimmingCharacters(in: .whitespaces)
            guard key == name else { continue }
            matches += 1
            found = String(item[item.index(after: equals)...].trimmingCharacters(in: .whitespaces))
        }
        return matches == 1 ? found : nil
    }

    static func setCookieHeader(value: String) -> String {
        "\(cookieName)=\(value); HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=3600"
    }

    /// Host and Origin checks for requests arriving through the tunnel. The Host must be the
    /// bare tunnel hostname; when an Origin is present it must be the exact https origin.
    static func allowsRequest(host: String?, origin: String?, tunnelHost: String, requireOrigin: Bool) -> Bool {
        let expectedHost = tunnelHost.lowercased()
        guard !expectedHost.isEmpty, let host, host.lowercased() == expectedHost else { return false }
        let expectedOrigin = "https://" + expectedHost
        if let origin { return origin.lowercased() == expectedOrigin }
        return !requireOrigin
    }

    private func verificationCode() -> String? {
        let range: UInt32 = 1_000_000
        let limit = UInt32(UInt64(UInt32.max) + 1 - (UInt64(UInt32.max) + 1) % UInt64(range))
        // Bounded so a broken injected source cannot spin forever.
        for _ in 0..<64 {
            guard let bytes = Self.generate(4, using: random) else { return nil }
            let value = UInt32(bytes[bytes.startIndex]) << 24
                | UInt32(bytes[bytes.startIndex + 1]) << 16
                | UInt32(bytes[bytes.startIndex + 2]) << 8
                | UInt32(bytes[bytes.startIndex + 3])
            guard value < limit else { continue }
            let digits = String(value % range)
            return String(repeating: "0", count: 6 - digits.count) + digits
        }
        return nil
    }

    private static func generate(_ count: Int, using random: (Int) -> Data) -> Data? {
        let data = random(count)
        return data.count == count ? data : nil
    }

    private static func digest(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)))
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (left, right) in zip(lhs, rhs) { difference |= left ^ right }
        return difference == 0
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Fresh 32-byte base64url secret used as the reconnect resume credential.
    static func makeResumeToken() -> String? {
        guard let bytes = generate(32, using: secureRandom) else { return nil }
        return base64url(bytes)
    }

    /// Constant-time comparison for secrets (compares SHA-256 digests).
    static func constantTimeTokenEqual(_ lhs: String, _ rhs: String) -> Bool {
        constantTimeEqual(digest(lhs), digest(rhs))
    }

    private static func secureRandom(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let status: Int32 = data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        return status == errSecSuccess ? data : Data()
    }
}
