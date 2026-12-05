import CryptoKit
import Foundation
import Security

/// Enrollment lasts for this host's launch. Only verifiers are retained after the token is handed to Settings.
@MainActor final class TrustedAgents {
    struct Client: Identifiable, Equatable {
        let id: UUID
        let name: String

        var fields: [String: Any] { ["trusted_client": name] }
        var leaseOwner: String { Self.leasePrefix + name }
        static let leasePrefix = "Trusted agent: "
    }

    private struct Enrollment {
        let client: Client
        let verifier: Data
        var recentRequests: [TimeInterval] = []
    }

    static let clientLimit = 16
    static let requestLimit = 12
    static let rateWindow: TimeInterval = 60
    static let pendingLimit = 4
    private var enrollments: [UUID: Enrollment] = [:]

    var clients: [Client] { enrollments.values.map(\.client).sorted { $0.name < $1.name } }

    func enroll(name rawName: String) throws -> (client: Client, token: String) {
        let name = rawName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.utf8.count <= 48, !rawName.unicodeScalars.contains(where: AgentCommandHost.invalidLineScalar) else {
            throw AkittyError.core("Enter a client name of 1 to 48 UTF-8 bytes on one line.")
        }
        guard !enrollments.values.contains(where: { $0.client.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw AkittyError.core("A trusted agent already uses that name. Revoke it before issuing a replacement token.")
        }
        guard enrollments.count < Self.clientLimit else { throw AkittyError.core("This launch can trust up to \(Self.clientLimit) clients.") }
        var secret = Data(count: 32)
        defer { secret.resetBytes(in: 0..<secret.count) }
        let status = secret.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard status == errSecSuccess else { throw AkittyError.core("Could not generate a trusted agent token.") }
        let client = Client(id: UUID(), name: name)
        let verifier = Data(HMAC<SHA256>.authenticationCode(for: Self.message(client.id), using: SymmetricKey(data: secret)))
        enrollments[client.id] = Enrollment(client: client, verifier: verifier)
        return (client, client.id.uuidString + "." + secret.base64EncodedString())
    }

    func authenticate(_ token: String) -> Client? {
        // The UUID is a public enrollment selector. CryptoKit verifies the fixed-size authenticator in constant time.
        guard token.utf8.count == 81 else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), let enrollment = enrollments[id],
              let secret = Data(base64Encoded: String(parts[1])), secret.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(enrollment.verifier, authenticating: Self.message(id), using: SymmetricKey(data: secret)) else { return nil }
        return enrollment.client
    }

    func contains(_ client: Client) -> Bool { enrollments[client.id]?.client == client }
    @discardableResult func revoke(_ id: UUID) -> Client? { enrollments.removeValue(forKey: id)?.client }

    /// Count admissions even when the pane later turns out to be unready or the caller disconnects.
    func consumeRequest(for client: Client, now: TimeInterval) -> Bool {
        guard var entry = enrollments[client.id] else { return false }
        entry.recentRequests.removeAll { now - $0 >= Self.rateWindow }
        guard entry.recentRequests.count < Self.requestLimit else { return false }
        entry.recentRequests.append(now)
        enrollments[client.id] = entry
        return true
    }

    private static func message(_ id: UUID) -> Data { Data(id.uuidString.utf8) }
}
