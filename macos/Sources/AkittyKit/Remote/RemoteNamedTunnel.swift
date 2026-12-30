import Combine
import Foundation
import Security

/// A Cloudflare tunnel on the user's own domain. Its address already exists in DNS, so a share
/// does not wait for Cloudflare to publish a new name.
struct RemoteNamedTunnel: Sendable {
    /// The loopback port for a tunnel set up in the Cloudflare dashboard, which keeps the service URL
    /// in the user's account. It is below macOS's ephemeral range, so no outgoing connection takes it.
    /// Tunnels AkiTTY created have no route there and use any free port, like a temporary address.
    static let servicePort: UInt16 = 47831
    static let serviceURL = "http://127.0.0.1:\(servicePort)"

    let hostname: String
    /// Reads the token when the tunnel starts, off the main thread: the keychain may ask the user.
    let readToken: @Sendable () throws -> String
    /// False when Settings keeps this address saved but new shares use a temporary one.
    var isDefault = true
    /// True for a tunnel AkiTTY created: cloudflared follows `--url`, so the port need not be fixed.
    var usesAnyPort = false

    /// Accepts a bare host or a pasted `https://` address. Returns nil for anything else, and for
    /// trycloudflare.com names, which cannot belong to a named tunnel.
    static func normalizedHostname(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("https://") { text.removeFirst("https://".count) }
        if text.hasSuffix("/") { text.removeLast() }
        guard text.utf8.count <= 253, text != "trycloudflare.com", !text.hasSuffix(".trycloudflare.com") else { return nil }
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.last?.contains(where: { !$0.isNumber }) == true else { return nil }
        for label in labels {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2d }) else { return nil }
        }
        return text
    }

    /// Finds the tunnel token in a pasted token or in the install command that Cloudflare's
    /// dashboard shows. A token is base64 JSON with the account, tunnel and secret.
    static func token(in input: String) -> String? {
        for word in input.split(whereSeparator: { $0.isWhitespace || "\"'=".contains($0) }).reversed() {
            var padded = String(word)
            padded += String(repeating: "=", count: (4 - padded.count % 4) % 4)
            guard let data = Data(base64Encoded: padded),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  ["a", "t", "s"].allSatisfy({ (object[$0] as? String)?.isEmpty == false }) else { continue }
            return padded
        }
        return nil
    }
}

/// Where the tunnel token is kept. Tests use a store that never touches the keychain.
protocol RemoteTunnelTokenStore: Sendable {
    func read() throws -> String
    func write(_ token: String) throws
    func remove() throws
}

struct RemoteTunnelKeychain: RemoteTunnelTokenStore {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
            return "The keychain did not allow access to the tunnel token: \(reason)"
        }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.defai.akitty.remote-control.tunnel",
         kSecAttrAccount as String: "cloudflare-tunnel-token"]
    }

    func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return String(decoding: data, as: UTF8.self)
    }

    func write(_ token: String) throws {
        let value = [kSecValueData as String: Data(token.utf8)]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(value) { $1 }
            item[kSecAttrLabel as String] = "AkiTTY Remote Control tunnel"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

/// The optional named tunnel from Settings. The host name is a preference; the token, which lets
/// anyone who has it serve that address, is only in the keychain.
@MainActor final class RemoteNamedTunnelSettings: ObservableObject {
    enum InputError: LocalizedError, Equatable {
        case hostname, token

        var errorDescription: String? {
            switch self {
            case .hostname: return "Enter a host name on your own domain, for example terminal.example.com."
            case .token: return "This is not a Cloudflare tunnel token. Paste the token, or the whole install command from the dashboard."
            }
        }
    }

    static let shared = RemoteNamedTunnelSettings()
    private static let hostnameKey = "remoteControlTunnelHostname"
    private static let temporaryKey = "remoteControlUsesTemporaryAddress"
    private static let anyPortKey = "remoteControlTunnelUsesAnyPort"

    @Published private(set) var hostname: String?
    /// Which address new shares use while a host name is saved.
    @Published var usesOwnAddress: Bool {
        didSet { defaults.set(!usesOwnAddress, forKey: Self.temporaryKey) }
    }
    private let defaults: UserDefaults
    private let store: any RemoteTunnelTokenStore

    init(defaults: UserDefaults = .standard, store: any RemoteTunnelTokenStore = RemoteTunnelKeychain()) {
        self.defaults = defaults
        self.store = store
        hostname = defaults.string(forKey: Self.hostnameKey).flatMap(RemoteNamedTunnel.normalizedHostname)
        usesOwnAddress = !defaults.bool(forKey: Self.temporaryKey)
    }

    var tunnel: RemoteNamedTunnel? {
        hostname.map { [store, usesOwnAddress, defaults] in
            RemoteNamedTunnel(hostname: $0, readToken: { try store.read() }, isDefault: usesOwnAddress,
                              usesAnyPort: defaults.bool(forKey: Self.anyPortKey)) }
    }

    /// An empty token keeps the saved one, so the host name can be corrected without it.
    /// `createdByAkitty` is only for a new token; a corrected host name still has the same tunnel.
    func save(hostname input: String, token tokenInput: String, createdByAkitty: Bool = false) throws {
        guard let name = RemoteNamedTunnel.normalizedHostname(input) else { throw InputError.hostname }
        let blank = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !blank || hostname == nil {
            guard let token = RemoteNamedTunnel.token(in: tokenInput) else { throw InputError.token }
            try store.write(token)
            defaults.set(createdByAkitty, forKey: Self.anyPortKey)
        }
        defaults.set(name, forKey: Self.hostnameKey)
        // Setting up an address is a request to use it; correcting a saved one keeps the choice.
        if hostname == nil { usesOwnAddress = true }
        hostname = name
    }

    func remove() throws {
        try store.remove()
        defaults.removeObject(forKey: Self.hostnameKey)
        defaults.removeObject(forKey: Self.temporaryKey)
        defaults.removeObject(forKey: Self.anyPortKey)
        hostname = nil
    }
}
