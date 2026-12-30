import Darwin
import Foundation
import Network
import Security

/// What the readiness probe last learned, reported only while it is still waiting.
enum RemoteTunnelWait: Equatable {
    /// An authoritative server says the name is not published, or DNS has no address yet.
    case unpublished
    /// The zone's name servers could not be asked and both public resolvers were unreachable.
    case dnsUnreachable
    /// A resolver returned an address, and that address did not answer `/ready` with 204.
    case notAnswering
}

/// Decides when a newly reported Cloudflare tunnel hostname is actually reachable. The probe
/// deliberately bypasses the system resolver for the tunnel host: a quick-tunnel name is often
/// not published yet when cloudflared prints it, and asking the Mac's resolver too early would
/// cache the negative answer for over a minute (and a phone scanning the QR would do the same).
protocol RemoteTunnelReadiness: AnyObject {
    func waitUntilReachable(host: String, timeout: TimeInterval,
                            progress: @escaping (RemoteTunnelWait) -> Void,
                            completion: @escaping (Bool) -> Void)
    func cancel()
}

/// Resolves the tunnel host with DNS-over-HTTPS, then opens a TLS connection to the resolved IPv4
/// address (using the tunnel host for SNI and certificate verification) and requests `GET /ready`.
/// Each DoH answer's addresses are tried in order within one poll before waiting to resolve again.
/// Completion is delivered on the main queue exactly once, with `true` on the first `204`, or
/// `false` on timeout or `cancel()`.
final class RemoteTunnelProbe: RemoteTunnelReadiness, @unchecked Sendable {
    static let pollInterval: TimeInterval = 2
    static let slowPollInterval: TimeInterval = 5
    /// A long wait re-resolves DNS less often once the quick tunnel has had time to publish.
    static let fastPollDuration: TimeInterval = 60
    static let requestTimeout: TimeInterval = 5
    static let attemptTimeout: TimeInterval = 5
    /// One authoritative UDP query. A non-authoritative answer counts as no answer.
    static let authoritativeTimeout: TimeInterval = 2
    static let maxAuthoritativeServers = 4
    static let maxResponseBytes = 4096

    static func pollDelay(elapsed: TimeInterval) -> TimeInterval {
        elapsed < fastPollDuration ? pollInterval : slowPollInterval
    }

    /// A DNS-over-HTTPS lookup that reached a resolver, or did not.
    enum DohOutcome: Equatable {
        /// The resolver answered. The list is empty when it had no address (or no NS record).
        case answered([String])
        case unreachable
    }

    /// DoH that distinguishes an empty answer from a resolver that could not be reached.
    typealias DohResolver = (_ name: String, _ type: String, _ completion: @escaping (DohOutcome) -> Void) -> () -> Void
    /// Looks up NS for one parent zone. `nil` means this lookup could not be made.
    typealias NameServerLookup = (_ zone: String, _ completion: @escaping ([String]?) -> Void) -> () -> Void
    /// System-resolver NS lookup for one parent zone. Never used for the tunnel host.
    typealias SystemNameServers = NameServerLookup
    /// Asks authoritative servers for A. `unavailable` means none of them gave an authoritative answer.
    typealias AuthoritativeLookup = (_ host: String, _ servers: [String],
                                     _ completion: @escaping (RemoteAuthoritativeResult) -> Void) -> () -> Void
    /// Starts one TLS readiness attempt against a resolved IPv4 address and returns a cancellation
    /// closure. The completion receives `true` when the endpoint answered `204`.
    typealias Connector = (_ address: String, _ host: String, _ completion: @escaping (Bool) -> Void) -> () -> Void

    private let queue = DispatchQueue(label: "com.defai.akitty.remote.probe")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let nameServers: NameServerLookup
    private let authoritative: AuthoritativeLookup
    private let resolver: DohResolver
    private let connector: Connector

    // Every property below is read and written only on `queue`.
    private var generation: UInt64 = 0
    private var host = ""
    private var completion: ((Bool) -> Void)?
    private var progress: ((RemoteTunnelWait) -> Void)?
    private var reportedWait: RemoteTunnelWait?
    /// Closed before a completion or cancel is queued, so a progress block already on the main
    /// queue can see that it must not run.
    private var progressGate: ProgressGate?
    private var startedAt: DispatchTime = .now()
    private var deadline: DispatchTime = .now()
    private var pollItem: DispatchWorkItem?
    private var timeoutItem: DispatchWorkItem?
    private var attemptTimeoutItem: DispatchWorkItem?
    private var attemptID: UInt64 = 0
    private var pollAddresses: [String] = []
    /// Set once an authoritative server has published the name. Later polls do not ask again.
    private var publishedAddresses: [String]?
    /// Name servers found for this wait. Kept until an authoritative query is unavailable.
    private var discoveredServers: [String]?
    private var cancelLookup: (() -> Void)?
    private var cancelConnector: (() -> Void)?

    init(nameServers: NameServerLookup? = nil, systemNameServers: SystemNameServers? = nil,
         authoritative: AuthoritativeLookup? = nil,
         resolver: DohResolver? = nil, connector: Connector? = nil) {
        let doh = resolver ?? Self.defaultResolver
        self.nameServers = nameServers ?? Self.discoveringNameServers(doh: doh, system: systemNameServers ?? Self.querySystemNameServers)
        self.authoritative = authoritative ?? Self.defaultAuthoritative
        self.resolver = doh
        self.connector = connector ?? Self.defaultConnector
        queue.setSpecific(key: queueKey, value: 1)
    }

    func waitUntilReachable(host: String, timeout: TimeInterval,
                            progress: @escaping (RemoteTunnelWait) -> Void = { _ in },
                            completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            self?.startOnQueue(host: host, timeout: timeout, progress: progress, completion: completion)
        }
    }

    func cancel() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            cancelCurrentOnQueue()
        } else {
            _ = queue.sync { cancelCurrentOnQueue() }
        }
    }

    // MARK: DoH parsing

    /// Extract the IPv4 addresses from a Cloudflare/Google DNS-over-HTTPS JSON answer.
    /// Returns an empty array for a non-zero status, malformed JSON or answers without a valid A record.
    static func parseAddresses(_ data: Data) -> [String] {
        parseValues(data, type: "A")
    }

    /// Records of one DoH type when `Status` is 0. NS values drop a trailing dot. Anything that
    /// is not a successful answer — including NXDOMAIN — is an empty list, not a transport failure.
    static func parseValues(_ data: Data, type: String) -> [String] {
        let wanted = type == "NS" ? 2 : 1
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any],
              let status = intValue(object["Status"]), status == 0,
              let answers = object["Answer"] as? [[String: Any]] else { return [] }
        var values: [String] = []
        for answer in answers {
            guard let recordType = intValue(answer["type"]), recordType == wanted,
                  let data = answer["data"] as? String else { continue }
            if wanted == 1 {
                guard isIPv4DottedQuad(data) else { continue }
                values.append(data)
            } else {
                var name = data
                if name.hasSuffix(".") { name.removeLast() }
                guard !name.isEmpty else { continue }
                values.append(name)
            }
        }
        return values
    }

    static func isIPv4DottedQuad(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return false }
            guard part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else { return false }
            if part.count > 1, part.first == "0" { return false }
            guard let octet = Int(part), octet <= 255 else { return false }
        }
        return true
    }

    private static func intValue(_ value: Any?) -> Int? {
        guard let value, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double,
              double >= -9_007_199_254_740_991, double <= 9_007_199_254_740_991 else { return nil }
        return Int(double)
    }

    // MARK: Default network dependencies

    /// One DoH endpoint; Cloudflare and Google return the same `Status`/`Answer` JSON shape.
    /// A transport or HTTP failure is `unreachable`. A parsed answer with no matching record is
    /// `answered([])`, including a non-zero DNS status.
    private static func dohResolver(hostname: String, path: String) -> DohResolver {
        return { name, type, completion in
            var components = URLComponents()
            components.scheme = "https"
            components.host = hostname
            components.path = path
            components.queryItems = [URLQueryItem(name: "name", value: name), URLQueryItem(name: "type", value: type)]
            guard let url = components.url else {
                completion(.unreachable)
                return {}
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = Self.requestTimeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.requestTimeout
            configuration.timeoutIntervalForResource = Self.requestTimeout
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            let session = URLSession(configuration: configuration)
            let task = session.dataTask(with: request) { data, response, error in
                // The combined resolver no longer cancels a lookup that has answered, and a
                // session that is never invalidated stays alive for the rest of a long wait.
                session.finishTasksAndInvalidate()
                guard error == nil, let http = response as? HTTPURLResponse, http.statusCode == 200, let data else {
                    completion(.unreachable)
                    return
                }
                completion(.answered(Self.parseValues(data, type: type)))
            }
            task.resume()
            return {
                task.cancel()
                session.invalidateAndCancel()
            }
        }
    }

    /// Parent zones only: drop the first label, then another, while at least two labels remain.
    /// The tunnel host itself is never included.
    static func parentZones(of host: String) -> [String] {
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 3 else { return [] }
        var zones: [String] = []
        var remaining = labels.count - 1
        while remaining >= 2 {
            zones.append(labels.suffix(remaining).joined(separator: "."))
            remaining -= 1
        }
        return zones
    }

    /// The first resolver that returns addresses wins. When every resolver has finished, an
    /// empty answer from any of them beats "all unreachable": only then is the name known to
    /// have no address. Completion runs exactly once, and not after the returned cancel closure runs.
    static func firstOutcome(of resolvers: [DohResolver]) -> DohResolver {
        return { name, type, completion in
            guard !resolvers.isEmpty else {
                completion(.unreachable)
                return {}
            }
            let state = FirstOutcomeState(count: resolvers.count)
            for (index, resolver) in resolvers.enumerated() {
                let cancel = resolver(name, type) { outcome in
                    state.answer(from: index, outcome: outcome, completion: completion)
                }
                state.storeCancel(cancel, for: index)
            }
            return { state.cancel() }
        }
    }

    /// DoH NS for one parent zone. An unreachable lookup, not an empty answer, tries the system resolver.
    static func discoveringNameServers(doh: @escaping DohResolver, system: @escaping SystemNameServers) -> NameServerLookup {
        return { zone, completion in
            let box = LookupCancel()
            box.set(doh(zone, "NS") { outcome in
                switch outcome {
                case .answered(let names):
                    completion(names)
                case .unreachable:
                    box.set(system(zone, completion))
                }
            })
            return { box.call() }
        }
    }

    private static func defaultResolver(name: String, type: String, completion: @escaping (DohOutcome) -> Void) -> () -> Void {
        let resolvers = [
            dohResolver(hostname: "1.1.1.1", path: "/dns-query"),
            dohResolver(hostname: "dns.google", path: "/resolve")
        ]
        return firstOutcome(of: resolvers)(name, type, completion)
    }

    static func querySystemNameServers(zone: String, completion: @escaping ([String]?) -> Void) -> () -> Void {
        let query = SystemNameServerQuery(zone: zone, completion: completion)
        query.start()
        return { query.cancel() }
    }

    private static func defaultAuthoritative(host: String, servers: [String],
                                             completion: @escaping (RemoteAuthoritativeResult) -> Void) -> () -> Void {
        let query = RemoteAuthoritativeQuery(host: host, servers: Array(servers.prefix(maxAuthoritativeServers)),
                                              completion: completion)
        query.start()
        return { query.cancel() }
    }

    private static func defaultConnector(address: String, host: String,
                                         completion: @escaping (Bool) -> Void) -> () -> Void {
        let probe = RemoteTunnelProbeConnection(address: address, host: host, completion: completion)
        return { probe.cancel() }
    }

    // MARK: State machine (all methods on `queue`)

    @discardableResult
    private func cancelCurrentOnQueue() -> UInt64 {
        let previous = completion
        completion = nil
        progress = nil
        progressGate?.close()
        progressGate = nil
        generation &+= 1
        let next = generation
        cancelResourcesOnQueue()
        publishedAddresses = nil
        discoveredServers = nil
        reportedWait = nil
        if let previous {
            DispatchQueue.main.async { previous(false) }
        }
        return next
    }

    private func finish(gen: UInt64, _ result: Bool) {
        guard gen == generation, let completion else { return }
        self.completion = nil
        progress = nil
        progressGate?.close()
        progressGate = nil
        generation &+= 1
        cancelResourcesOnQueue()
        publishedAddresses = nil
        discoveredServers = nil
        reportedWait = nil
        DispatchQueue.main.async { completion(result) }
    }

    private func report(_ wait: RemoteTunnelWait, gen: UInt64) {
        guard gen == generation, completion != nil, reportedWait != wait, let progress, let gate = progressGate else { return }
        reportedWait = wait
        DispatchQueue.main.async {
            guard gate.isOpen else { return }
            progress(wait)
        }
    }

    private func cancelResourcesOnQueue() {
        pollItem?.cancel()
        pollItem = nil
        timeoutItem?.cancel()
        timeoutItem = nil
        attemptTimeoutItem?.cancel()
        attemptTimeoutItem = nil
        attemptID &+= 1
        cancelLookup?()
        cancelLookup = nil
        cancelConnector?()
        cancelConnector = nil
        pollAddresses = []
    }

    private func startOnQueue(host: String, timeout: TimeInterval, progress: @escaping (RemoteTunnelWait) -> Void,
                              completion: @escaping (Bool) -> Void) {
        let gen = cancelCurrentOnQueue()
        guard Self.isValidHost(host) else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        self.host = host
        self.completion = completion
        self.progress = progress
        progressGate = ProgressGate()
        reportedWait = nil
        publishedAddresses = nil
        discoveredServers = nil
        startedAt = .now()
        deadline = .now() + max(0, timeout)
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.timeoutFired(gen: gen)
        }
        self.timeoutItem = timeoutItem
        queue.asyncAfter(deadline: deadline, execute: timeoutItem)
        attempt(gen: gen)
    }

    private func timeoutFired(gen: UInt64) {
        finish(gen: gen, false)
    }

    private func attempt(gen: UInt64) {
        guard gen == generation, completion != nil else { return }
        pollItem = nil
        if DispatchTime.now() >= deadline {
            finish(gen: gen, false)
            return
        }
        pollAddresses = []
        attemptID &+= 1
        let attempt = attemptID
        if publishedAddresses != nil {
            resolvePublic(gen: gen, attempt: attempt)
        } else if let servers = discoveredServers {
            askAuthoritative(gen: gen, attempt: attempt, servers: servers)
        } else {
            discoverZone(gen: gen, attempt: attempt, zones: Self.parentZones(of: host), index: 0)
        }
    }

    /// Ask NS for each parent until one answers with servers. The tunnel host is not in `zones`.
    private func discoverZone(gen: UInt64, attempt: UInt64, zones: [String], index: Int) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        guard index < zones.count else {
            // No authoritative answer is available. Fall back to public DoH for this poll.
            resolvePublic(gen: gen, attempt: attempt, authoritativeUnavailable: true)
            return
        }
        let zone = zones[index]
        let cancel = nameServers(zone) { [weak self] names in
            self?.queue.async { [weak self] in
                self?.zoneDiscovered(gen: gen, attempt: attempt, zones: zones, index: index, names: names)
            }
        }
        cancelLookup = cancel
    }

    private func zoneDiscovered(gen: UInt64, attempt: UInt64, zones: [String], index: Int, names: [String]?) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = cancelLookup
        cancelLookup = nil
        cancel?()
        if let names, !names.isEmpty {
            let servers = Array(names.prefix(Self.maxAuthoritativeServers))
            discoveredServers = servers
            askAuthoritative(gen: gen, attempt: attempt, servers: servers)
            return
        }
        discoverZone(gen: gen, attempt: attempt, zones: zones, index: index + 1)
    }

    private func askAuthoritative(gen: UInt64, attempt: UInt64, servers: [String]) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = authoritative(host, servers) { [weak self] result in
            self?.queue.async { [weak self] in
                self?.authoritativeCompleted(gen: gen, attempt: attempt, result: result)
            }
        }
        cancelLookup = cancel
    }

    private func authoritativeCompleted(gen: UInt64, attempt: UInt64, result: RemoteAuthoritativeResult) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = cancelLookup
        cancelLookup = nil
        cancel?()
        switch result {
        case .published(let addresses):
            publishedAddresses = addresses
            resolvePublic(gen: gen, attempt: attempt)
        case .notPublished:
            report(.unpublished, gen: gen)
            schedulePoll(gen: gen)
        case .unavailable:
            discoveredServers = nil
            resolvePublic(gen: gen, attempt: attempt, authoritativeUnavailable: true)
        }
    }

    private func resolvePublic(gen: UInt64, attempt: UInt64, authoritativeUnavailable: Bool = false) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = resolver(host, "A") { [weak self] outcome in
            self?.queue.async { [weak self] in
                self?.resolveCompleted(gen: gen, attempt: attempt, outcome: outcome,
                                       authoritativeUnavailable: authoritativeUnavailable)
            }
        }
        cancelLookup = cancel
    }

    private func resolveCompleted(gen: UInt64, attempt: UInt64, outcome: DohOutcome, authoritativeUnavailable: Bool) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = cancelLookup
        cancelLookup = nil
        cancel?()
        switch outcome {
        case .answered(let addresses) where !addresses.isEmpty:
            pollAddresses = addresses
            probeNextAddress(gen: gen)
        case .answered:
            // The resolvers answered and have no address. Do not substitute the authoritative
            // addresses: those are only a fallback when both resolvers are unreachable.
            report(.unpublished, gen: gen)
            schedulePoll(gen: gen)
        case .unreachable:
            if authoritativeUnavailable {
                report(.dnsUnreachable, gen: gen)
                schedulePoll(gen: gen)
            } else if let published = publishedAddresses, !published.isEmpty {
                pollAddresses = published
                probeNextAddress(gen: gen)
            } else {
                report(.unpublished, gen: gen)
                schedulePoll(gen: gen)
            }
        }
    }

    /// Try the next address from the current DoH answer immediately. Only once every address has
    /// failed does the probe wait for the poll interval and resolve again.
    private func probeNextAddress(gen: UInt64) {
        guard gen == generation, completion != nil else { return }
        clearAttemptOnQueue()
        guard DispatchTime.now() < deadline else {
            finish(gen: gen, false)
            return
        }
        while !pollAddresses.isEmpty {
            let address = pollAddresses.removeFirst()
            guard IPv4Address(address) != nil else { continue }
            startProbe(address: address, gen: gen)
            return
        }
        schedulePoll(gen: gen)
    }

    private func startProbe(address: String, gen: UInt64) {
        guard gen == generation, completion != nil else { return }
        attemptID &+= 1
        let attempt = attemptID
        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.attemptTimedOut(gen: gen, attempt: attempt)
        }
        attemptTimeoutItem = timeoutItem
        queue.asyncAfter(deadline: .now() + Self.attemptTimeout, execute: timeoutItem)
        let cancel = connector(address, host) { [weak self] ready in
            self?.queue.async { [weak self] in
                self?.probeCompleted(gen: gen, attempt: attempt, ready: ready)
            }
        }
        cancelConnector = cancel
    }

    private func probeCompleted(gen: UInt64, attempt: UInt64, ready: Bool) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        if ready {
            finish(gen: gen, true)
        } else {
            report(.notAnswering, gen: gen)
            attemptFailed(gen: gen, attempt: attempt)
        }
    }

    private func attemptTimedOut(gen: UInt64, attempt: UInt64) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        report(.notAnswering, gen: gen)
        attemptFailed(gen: gen, attempt: attempt)
    }

    private func attemptFailed(gen: UInt64, attempt: UInt64) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        clearAttemptOnQueue()
        if DispatchTime.now() >= deadline {
            finish(gen: gen, false)
            return
        }
        if !pollAddresses.isEmpty {
            probeNextAddress(gen: gen)
            return
        }
        schedulePoll(gen: gen)
    }

    private func schedulePoll(gen: UInt64) {
        guard gen == generation, completion != nil else { return }
        if DispatchTime.now() >= deadline {
            finish(gen: gen, false)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.pollFired(gen: gen)
        }
        pollItem = item
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000_000
        queue.asyncAfter(deadline: .now() + Self.pollDelay(elapsed: elapsed), execute: item)
    }

    private func pollFired(gen: UInt64) {
        guard gen == generation, completion != nil else { return }
        pollItem = nil
        if DispatchTime.now() >= deadline {
            finish(gen: gen, false)
            return
        }
        attempt(gen: gen)
    }

    private func clearAttemptOnQueue() {
        attemptTimeoutItem?.cancel()
        attemptTimeoutItem = nil
        attemptID &+= 1
        cancelLookup?()
        cancelLookup = nil
        cancelConnector?()
        cancelConnector = nil
    }

    fileprivate static func statusLine(in data: Data) -> Data? {
        if let range = data.range(of: Data("\r\n".utf8)) {
            return Data(data[..<range.lowerBound])
        }
        if let range = data.range(of: Data("\n".utf8)) {
            return Data(data[..<range.lowerBound])
        }
        return nil
    }

    fileprivate static func isReadyStatusLine(_ line: Data) -> Bool {
        guard let text = String(bytes: line, encoding: .utf8) else { return false }
        return text.hasPrefix("HTTP/1.1 204") || text.hasPrefix("HTTP/2 204")
    }

    private static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        return host.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a)
                || byte == 0x2d || byte == 0x2e
        }
    }
}

/// One TLS readiness attempt against a resolved IPv4 address. All state lives on `queue`; a
/// completion is delivered at most once, and `cancel()` suppresses any later completion.
private final class RemoteTunnelProbeConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.defai.akitty.remote.probe.connection")
    private var connection: NWConnection?
    private var completion: ((Bool) -> Void)?
    private var buffer = Data()

    init(address: String, host: String, completion: @escaping (Bool) -> Void) {
        guard let ipv4 = IPv4Address(address) else {
            completion(false)
            return
        }
        self.completion = completion
        let tls = NWProtocolTLS.Options()
        // Set the tunnel hostname as SNI and as the verification name while connecting to the
        // resolved literal address; default certificate verification stays in place.
        host.withCString { name in
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: .ipv4(ipv4), port: .https, using: parameters)
        self.connection = connection
        let request = Data("GET /ready HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: akitty-remote-probe\r\nConnection: close\r\n\r\n".utf8)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            self.stateChanged(state, connection: connection, request: request)
        }
        connection.start(queue: queue)
    }

    func cancel() {
        queue.async { self.stop(report: nil) }
    }

    private func stateChanged(_ state: NWConnection.State, connection: NWConnection, request: Data) {
        guard self.connection === connection, completion != nil else { return }
        switch state {
        case .ready:
            connection.send(content: request, completion: .contentProcessed { [weak self, weak connection] error in
                guard let self, let connection else { return }
                self.queue.async { [weak self] in
                    guard let self, self.connection === connection, self.completion != nil else { return }
                    if error != nil {
                        self.stop(report: false)
                    } else {
                        self.receive(connection: connection)
                    }
                }
            })
        case .failed, .cancelled:
            stop(report: false)
        default:
            break
        }
    }

    private func receive(connection: NWConnection) {
        guard self.connection === connection, completion != nil else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: RemoteTunnelProbe.maxResponseBytes) { [weak self, weak connection] data, _, isComplete, error in
            guard let self, let connection else { return }
            self.queue.async { [weak self] in
                self?.responseReceived(data: data, isComplete: isComplete, error: error, connection: connection)
            }
        }
    }

    private func responseReceived(data: Data?, isComplete: Bool, error: Error?, connection: NWConnection) {
        guard self.connection === connection, completion != nil else { return }
        if let data, !data.isEmpty {
            let room = RemoteTunnelProbe.maxResponseBytes - buffer.count
            if room > 0 { buffer.append(data.prefix(room)) }
        }
        if let line = RemoteTunnelProbe.statusLine(in: buffer) {
            stop(report: RemoteTunnelProbe.isReadyStatusLine(line))
            return
        }
        if error != nil || isComplete || buffer.count >= RemoteTunnelProbe.maxResponseBytes {
            stop(report: false)
            return
        }
        receive(connection: connection)
    }

    private func stop(report: Bool?) {
        guard let completion else {
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            connection = nil
            return
        }
        self.completion = nil
        let connection = self.connection
        self.connection = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        if let report { completion(report) }
    }
}

/// Closed on the probe queue before completion or cancel is delivered, so a progress callback
/// already queued on the main thread does not run afterwards.
private final class ProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true
    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }
    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open
    }
}

enum RemoteAuthoritativeResult: Equatable {
    case published([String])
    case notPublished
    case unavailable
}

/// What one UDP answer means. A missing AA bit is `rejected`: an intercepting resolver must not
/// count as the zone's answer.
enum RemoteDNSVerdict: Equatable {
    case published([String])
    case notPublished
    case rejected
}

enum RemoteDNS {
    static func encodeQuery(id: UInt16, host: String) -> Data? {
        var data = Data()
        append16(id, to: &data)
        append16(0, to: &data)
        append16(1, to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        append16(0, to: &data)
        guard appendName(host, to: &data) else { return nil }
        append16(1, to: &data)
        append16(1, to: &data)
        return data
    }

    /// Parses an A response. Returns nil when the packet is truncated, the question does not match,
    /// or a compression pointer loops.
    static func classify(response: Data, id: UInt16, host: String) -> RemoteDNSVerdict? {
        // A slice's indices need not start at 0. Copying rebases them.
        let response = Data(response)
        guard response.count >= 12 else { return nil }
        let responseID = read16(response, 0)
        let flags = read16(response, 2)
        guard responseID == id else { return .rejected }
        let qr = (flags & 0x8000) != 0
        guard qr else { return .rejected }
        let truncated = (flags & 0x0200) != 0
        guard !truncated else { return .rejected }
        let opcode = (flags & 0x7800) >> 11
        guard opcode == 0 else { return .rejected }
        let aa = (flags & 0x0400) != 0
        let rcode = flags & 0x000F
        let qd = read16(response, 4)
        let an = read16(response, 6)
        guard qd == 1 else { return .rejected }
        var offset = 12
        guard let question = readName(response, &offset),
              question.lowercased() == host.lowercased() else { return nil }
        guard offset + 4 <= response.count else { return nil }
        let qtype = read16(response, offset)
        let qclass = read16(response, offset + 2)
        offset += 4
        guard qtype == 1, qclass == 1 else { return .rejected }
        guard aa else { return .rejected }
        if rcode == 3 { return .notPublished }
        guard rcode == 0 else { return .rejected }
        var addresses: [String] = []
        for _ in 0..<an {
            guard readName(response, &offset) != nil else { return nil }
            guard offset + 10 <= response.count else { return nil }
            let type = read16(response, offset)
            let recordClass = read16(response, offset + 2)
            let rdlength = Int(read16(response, offset + 8))
            offset += 10
            guard offset + rdlength <= response.count else { return nil }
            if type == 1, recordClass == 1, rdlength == 4 {
                let bytes = response[offset..<(offset + 4)]
                addresses.append(bytes.map { String($0) }.joined(separator: "."))
            }
            offset += rdlength
        }
        if addresses.isEmpty { return .notPublished }
        return .published(addresses)
    }

    private static func append16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendName(_ host: String, to data: inout Data) -> Bool {
        let labels = host.split(separator: ".")
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard (1...63).contains(label.utf8.count) else { return false }
            data.append(UInt8(label.utf8.count))
            data.append(contentsOf: label.utf8)
        }
        data.append(0)
        return true
    }

    private static func read16(_ data: Data, _ offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func readName(_ data: Data, _ offset: inout Int) -> String? {
        var cursor = offset
        var labels: [String] = []
        var jumped = false
        var seenPointers = Set<Int>()
        var steps = 0
        while steps < 128 {
            steps += 1
            guard cursor < data.count else { return nil }
            let length = Int(data[cursor])
            if length == 0 {
                if !jumped { offset = cursor + 1 }
                return labels.joined(separator: ".")
            }
            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < data.count else { return nil }
                let pointer = ((length & 0x3F) << 8) | Int(data[cursor + 1])
                guard pointer < data.count, seenPointers.insert(pointer).inserted else { return nil }
                if !jumped { offset = cursor + 2 }
                jumped = true
                cursor = pointer
                continue
            }
            guard length & 0xC0 == 0 else { return nil }
            cursor += 1
            guard cursor + length <= data.count else { return nil }
            let bytes = data[cursor..<(cursor + length)]
            guard let text = String(bytes: bytes, encoding: .utf8) else { return nil }
            labels.append(text)
            cursor += length
            if !jumped { offset = cursor }
        }
        return nil
    }
}

/// UDP/53 to at most four name servers. Published from any wins. notPublished only when every
/// server that answered authoritatively said so. No answer, or only non-AA answers, is unavailable.
private final class RemoteAuthoritativeQuery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.defai.akitty.remote.probe.authoritative")
    private let host: String
    private let servers: [String]
    private var completion: ((RemoteAuthoritativeResult) -> Void)?
    private var pending = 0
    private var answeredNotPublished = 0
    private var connections: [NWConnection] = []

    init(host: String, servers: [String], completion: @escaping (RemoteAuthoritativeResult) -> Void) {
        self.host = host
        self.servers = servers
        self.completion = completion
    }

    func start() {
        queue.async { self.startOnQueue() }
    }

    func cancel() {
        queue.async { self.finish(.unavailable, drop: true) }
    }

    private func startOnQueue() {
        guard completion != nil else { return }
        guard !servers.isEmpty, let queryID = RemoteDNS.encodeQuery(id: UInt16.random(in: 1...UInt16.max), host: host) else {
            finish(.unavailable, drop: false)
            return
        }
        // The ID is inside the packet. Recover it for the check.
        let id = (UInt16(queryID[0]) << 8) | UInt16(queryID[1])
        pending = servers.count
        for server in servers {
            let connection = NWConnection(host: NWEndpoint.Host(server), port: 53, using: .udp)
            connections.append(connection)
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection else { return }
                if case .ready = state {
                    connection.send(content: queryID, completion: .contentProcessed { _ in })
                } else if case .failed = state {
                    self.queue.async { self.serverFailed(connection) }
                }
            }
            connection.start(queue: queue)
            connection.receiveMessage { [weak self, weak connection] data, _, _, error in
                guard let self, let connection else { return }
                self.queue.async {
                    self.serverAnswered(connection, data: data, error: error, id: id)
                }
            }
            queue.asyncAfter(deadline: .now() + RemoteTunnelProbe.authoritativeTimeout) { [weak self, weak connection] in
                guard let self, let connection else { return }
                self.serverFailed(connection)
            }
        }
    }

    private func serverAnswered(_ connection: NWConnection, data: Data?, error: NWError?, id: UInt16) {
        guard connections.contains(where: { $0 === connection }), completion != nil else { return }
        retire(connection)
        if error == nil, let data, let verdict = RemoteDNS.classify(response: data, id: id, host: host) {
            switch verdict {
            case .published(let addresses):
                finish(.published(addresses), drop: false)
                return
            case .notPublished:
                answeredNotPublished += 1
            case .rejected:
                break
            }
        }
        accountOne()
    }

    private func serverFailed(_ connection: NWConnection) {
        guard connections.contains(where: { $0 === connection }) else { return }
        retire(connection)
        accountOne()
    }

    private func retire(_ connection: NWConnection) {
        connection.stateUpdateHandler = nil
        connection.cancel()
        connections.removeAll { $0 === connection }
    }

    private func accountOne() {
        pending -= 1
        guard pending <= 0, completion != nil else { return }
        if answeredNotPublished > 0 {
            finish(.notPublished, drop: false)
        } else {
            finish(.unavailable, drop: false)
        }
    }

    private func finish(_ result: RemoteAuthoritativeResult, drop: Bool) {
        guard let completion else {
            for connection in connections { connection.cancel() }
            connections.removeAll()
            return
        }
        self.completion = nil
        for connection in connections { connection.cancel() }
        connections.removeAll()
        if !drop { completion(result) }
    }
}

/// Like `FirstAnswerState`, but an empty answer and an unreachable resolver are different, and
/// the result is unreachable only when every resolver was unreachable.
private final class FirstOutcomeState: @unchecked Sendable {
    private let lock = NSLock()
    private let count: Int
    private var finished = false
    private var answered: [Bool]
    private var emptyAnswers = 0
    private var unreachable = 0
    private var cancelNeeded: [Bool]
    private var cancels: [(() -> Void)?]

    init(count: Int) {
        self.count = count
        answered = Array(repeating: false, count: count)
        cancelNeeded = Array(repeating: false, count: count)
        cancels = Array(repeating: nil, count: count)
    }

    func answer(from index: Int, outcome: RemoteTunnelProbe.DohOutcome, completion: @escaping (RemoteTunnelProbe.DohOutcome) -> Void) {
        var delivered: RemoteTunnelProbe.DohOutcome?
        var toCancel: [() -> Void] = []
        lock.lock()
        if !finished, !answered[index] {
            answered[index] = true
            switch outcome {
            case .answered(let addresses) where !addresses.isEmpty:
                finished = true
                for other in 0..<count where other != index { collectCancel(other, into: &toCancel) }
                delivered = .answered(addresses)
            case .answered:
                emptyAnswers += 1
            case .unreachable:
                unreachable += 1
            }
            if !finished, emptyAnswers + unreachable == count {
                finished = true
                delivered = emptyAnswers > 0 ? .answered([]) : .unreachable
            }
        }
        let cancels = toCancel
        lock.unlock()
        for cancel in cancels { cancel() }
        if let delivered { completion(delivered) }
    }

    func storeCancel(_ cancel: @escaping () -> Void, for index: Int) {
        lock.lock()
        let callNow = cancelNeeded[index]
        cancelNeeded[index] = false
        if !finished, !callNow { cancels[index] = cancel }
        lock.unlock()
        if callNow { cancel() }
    }

    func cancel() {
        var toCancel: [() -> Void] = []
        lock.lock()
        if !finished {
            finished = true
            for index in 0..<count { collectCancel(index, into: &toCancel) }
        }
        let cancels = toCancel
        lock.unlock()
        for cancel in cancels { cancel() }
    }

    private func collectCancel(_ index: Int, into list: inout [() -> Void]) {
        if let cancel = cancels[index] {
            cancels[index] = nil
            list.append(cancel)
        } else {
            cancelNeeded[index] = true
        }
    }
}

/// Lets a DoH cancel be replaced by the system-resolver cancel.
private final class LookupCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancel: (() -> Void)?
    private var cancelled = false

    func set(_ cancel: @escaping () -> Void) {
        lock.lock()
        let run = cancelled
        if !run { self.cancel = cancel }
        lock.unlock()
        if run { cancel() }
    }

    func call() {
        lock.lock()
        cancelled = true
        let cancel = self.cancel
        self.cancel = nil
        lock.unlock()
        cancel?()
    }
}

/// NS lookup through dns_sd for one parent zone. Bounded and cancellable. The rdata is a domain name.
private final class SystemNameServerQuery: @unchecked Sendable {
    private let zone: String
    private let queue = DispatchQueue(label: "com.defai.akitty.remote.probe.system-ns")
    private var completion: (([String]?) -> Void)?
    private var service: DNSServiceRef?
    private var names: [String] = []
    private var contextHeld = false

    init(zone: String, completion: @escaping ([String]?) -> Void) {
        self.zone = zone
        self.completion = completion
    }

    func start() {
        queue.async { self.startOnQueue() }
    }

    func cancel() {
        queue.async { self.finish(nil, drop: true) }
    }

    private func startOnQueue() {
        guard completion != nil else { return }
        var name = zone
        if !name.hasSuffix(".") { name += "." }
        let retained = Unmanaged.passRetained(self)
        var ref: DNSServiceRef?
        let error = DNSServiceQueryRecord(&ref, 0, 0, name, UInt16(kDNSServiceType_NS), UInt16(kDNSServiceClass_IN), { _, flags, _, errorCode, _, _, _, rdlen, rdata, _, context in
            guard let context else { return }
            let query = Unmanaged<SystemNameServerQuery>.fromOpaque(context).takeUnretainedValue()
            // Already on `queue`. The record data is valid only during this call.
            query.received(error: errorCode, flags: flags, rdata: rdata, length: rdlen)
        }, retained.toOpaque())
        guard error == kDNSServiceErr_NoError, let ref else {
            retained.release()
            finish(nil, drop: false)
            return
        }
        contextHeld = true
        service = ref
        DNSServiceSetDispatchQueue(ref, queue)
        queue.asyncAfter(deadline: .now() + RemoteTunnelProbe.authoritativeTimeout) { [weak self] in
            guard let self else { return }
            self.finish(self.names.isEmpty ? nil : self.names, drop: false)
        }
    }

    private func received(error: DNSServiceErrorType, flags: DNSServiceFlags, rdata: UnsafeRawPointer?, length: UInt16) {
        guard completion != nil else { return }
        if error == kDNSServiceErr_NoError, let rdata, length > 0,
           let name = Self.parseName(Data(bytes: rdata, count: Int(length))) {
            names.append(name)
        }
        let more = (flags & DNSServiceFlags(kDNSServiceFlagsMoreComing)) != 0
        guard !more else { return }
        if error == kDNSServiceErr_NoSuchRecord {
            finish([], drop: false)
        } else if error == kDNSServiceErr_NoError || !names.isEmpty {
            finish(names, drop: false)
        } else {
            finish(nil, drop: false)
        }
    }

    private func finish(_ names: [String]?, drop: Bool) {
        guard let completion else {
            deallocate()
            return
        }
        self.completion = nil
        deallocate()
        if !drop { completion(names) }
        if contextHeld {
            contextHeld = false
            Unmanaged.passUnretained(self).release()
        }
    }

    private func deallocate() {
        if let service {
            DNSServiceRefDeallocate(service)
            self.service = nil
        }
    }

    private static func parseName(_ data: Data) -> String? {
        var labels: [String] = []
        var cursor = data.startIndex
        var steps = 0
        while cursor < data.endIndex, steps < 128 {
            steps += 1
            let length = Int(data[cursor])
            if length == 0 { return labels.joined(separator: ".") }
            if length & 0xC0 != 0 { return nil }
            cursor = data.index(after: cursor)
            guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
            let end = data.index(cursor, offsetBy: length)
            guard let text = String(bytes: data[cursor..<end], encoding: .utf8) else { return nil }
            labels.append(text)
            cursor = end
        }
        return nil
    }
}
