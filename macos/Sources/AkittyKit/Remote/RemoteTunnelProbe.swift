import Foundation
import Network
import Security

/// Decides when a newly reported Cloudflare tunnel hostname is actually reachable. The probe
/// deliberately bypasses the system resolver for the tunnel host: a quick-tunnel name is often
/// not published yet when cloudflared prints it, and asking the Mac's resolver too early would
/// cache the negative answer for over a minute (and a phone scanning the QR would do the same).
protocol RemoteTunnelReadiness: AnyObject {
    func waitUntilReachable(host: String, timeout: TimeInterval, completion: @escaping (Bool) -> Void)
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
    static let maxResponseBytes = 4096

    static func pollDelay(elapsed: TimeInterval) -> TimeInterval {
        elapsed < fastPollDuration ? pollInterval : slowPollInterval
    }

    /// Starts a DoH lookup and returns a cancellation closure. The completion receives the parsed
    /// IPv4 addresses, or an empty array when the lookup failed.
    typealias Resolver = (_ host: String, _ completion: @escaping ([String]) -> Void) -> () -> Void
    /// Starts one TLS readiness attempt against a resolved IPv4 address and returns a cancellation
    /// closure. The completion receives `true` when the endpoint answered `204`.
    typealias Connector = (_ address: String, _ host: String, _ completion: @escaping (Bool) -> Void) -> () -> Void

    private let queue = DispatchQueue(label: "com.defai.akitty.remote.probe")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let resolver: Resolver
    private let connector: Connector

    // Every property below is read and written only on `queue`.
    private var generation: UInt64 = 0
    private var host = ""
    private var completion: ((Bool) -> Void)?
    private var startedAt: DispatchTime = .now()
    private var deadline: DispatchTime = .now()
    private var pollItem: DispatchWorkItem?
    private var timeoutItem: DispatchWorkItem?
    private var attemptTimeoutItem: DispatchWorkItem?
    private var attemptID: UInt64 = 0
    private var pollAddresses: [String] = []
    private var cancelResolver: (() -> Void)?
    private var cancelConnector: (() -> Void)?

    init(resolver: Resolver? = nil, connector: Connector? = nil) {
        self.resolver = resolver ?? Self.defaultResolver
        self.connector = connector ?? Self.defaultConnector
        queue.setSpecific(key: queueKey, value: 1)
    }

    func waitUntilReachable(host: String, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        queue.async { [weak self] in
            self?.startOnQueue(host: host, timeout: timeout, completion: completion)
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
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any],
              let status = intValue(object["Status"]), status == 0,
              let answers = object["Answer"] as? [[String: Any]] else { return [] }
        var addresses: [String] = []
        for answer in answers {
            guard let type = intValue(answer["type"]), type == 1,
                  let address = answer["data"] as? String,
                  isIPv4DottedQuad(address) else { continue }
            addresses.append(address)
        }
        return addresses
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
    private static func dohResolver(hostname: String, path: String) -> Resolver {
        return { host, completion in
            var components = URLComponents()
            components.scheme = "https"
            components.host = hostname
            components.path = path
            components.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
            guard let url = components.url else {
                completion([])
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
                    completion([])
                    return
                }
                completion(Self.parseAddresses(data))
            }
            task.resume()
            return {
                task.cancel()
                session.invalidateAndCancel()
            }
        }
    }

    /// Combines resolvers so the first non-empty answer wins and cancels the others. When every
    /// resolver answers with nothing, the result is empty. Completion runs exactly once and no
    /// completion is delivered after the returned cancel closure runs.
    static func firstAnswer(of resolvers: [Resolver]) -> Resolver {
        return { host, completion in
            guard !resolvers.isEmpty else {
                completion([])
                return {}
            }
            let state = FirstAnswerState(count: resolvers.count)
            for (index, resolver) in resolvers.enumerated() {
                let cancel = resolver(host) { addresses in
                    state.answer(from: index, addresses: addresses, completion: completion)
                }
                state.storeCancel(cancel, for: index)
            }
            return { state.cancel() }
        }
    }

    private static func defaultResolver(host: String, completion: @escaping ([String]) -> Void) -> () -> Void {
        let resolvers = [
            dohResolver(hostname: "1.1.1.1", path: "/dns-query"),
            dohResolver(hostname: "dns.google", path: "/resolve")
        ]
        return firstAnswer(of: resolvers)(host, completion)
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
        generation &+= 1
        let next = generation
        cancelResourcesOnQueue()
        if let previous {
            DispatchQueue.main.async { previous(false) }
        }
        return next
    }

    private func finish(gen: UInt64, _ result: Bool) {
        guard gen == generation, let completion else { return }
        self.completion = nil
        generation &+= 1
        cancelResourcesOnQueue()
        DispatchQueue.main.async { completion(result) }
    }

    private func cancelResourcesOnQueue() {
        pollItem?.cancel()
        pollItem = nil
        timeoutItem?.cancel()
        timeoutItem = nil
        attemptTimeoutItem?.cancel()
        attemptTimeoutItem = nil
        attemptID &+= 1
        cancelResolver?()
        cancelResolver = nil
        cancelConnector?()
        cancelConnector = nil
        pollAddresses = []
    }

    private func startOnQueue(host: String, timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        let gen = cancelCurrentOnQueue()
        guard Self.isValidHost(host) else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        self.host = host
        self.completion = completion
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
        resolve(host: host, gen: gen, attempt: attempt)
    }

    private func resolve(host: String, gen: UInt64, attempt: UInt64) {
        let cancel = resolver(host) { [weak self] addresses in
            self?.queue.async { [weak self] in
                self?.resolveCompleted(gen: gen, attempt: attempt, addresses: addresses)
            }
        }
        cancelResolver = cancel
    }

    private func resolveCompleted(gen: UInt64, attempt: UInt64, addresses: [String]) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
        let cancel = cancelResolver
        cancelResolver = nil
        cancel?()
        pollAddresses = addresses
        probeNextAddress(gen: gen)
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
            attemptFailed(gen: gen, attempt: attempt)
        }
    }

    private func attemptTimedOut(gen: UInt64, attempt: UInt64) {
        guard gen == generation, attempt == attemptID, completion != nil else { return }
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
        cancelResolver?()
        cancelResolver = nil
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

/// Thread-safe coordinator for `RemoteTunnelProbe.firstAnswer(of:)`: the first non-empty answer
/// wins and cancels the other pending resolvers, duplicate or late answers are ignored, and the
/// completion is delivered at most once. Resolver callbacks may arrive on any queue.
private final class FirstAnswerState: @unchecked Sendable {
    private let lock = NSLock()
    private let count: Int
    private var finished = false
    private var answered: [Bool]
    private var answeredEmpty = 0
    private var cancelNeeded: [Bool]
    private var cancels: [(() -> Void)?]

    init(count: Int) {
        self.count = count
        answered = Array(repeating: false, count: count)
        cancelNeeded = Array(repeating: false, count: count)
        cancels = Array(repeating: nil, count: count)
    }

    func answer(from index: Int, addresses: [String], completion: @escaping ([String]) -> Void) {
        var delivered: [String]?
        var toCancel: [() -> Void] = []
        lock.lock()
        if !finished, !answered[index] {
            answered[index] = true
            if !addresses.isEmpty {
                finished = true
                for other in 0..<count where other != index {
                    collectCancel(other, into: &toCancel)
                }
                delivered = addresses
            } else {
                answeredEmpty += 1
                if answeredEmpty == count {
                    finished = true
                    delivered = []
                }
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
        if !finished, !callNow {
            cancels[index] = cancel
        }
        lock.unlock()
        if callNow { cancel() }
    }

    func cancel() {
        var toCancel: [() -> Void] = []
        lock.lock()
        if !finished {
            finished = true
            for index in 0..<count {
                collectCancel(index, into: &toCancel)
            }
        }
        let cancels = toCancel
        lock.unlock()
        for cancel in cancels { cancel() }
    }

    /// Must be called with `lock` held.
    private func collectCancel(_ index: Int, into list: inout [() -> Void]) {
        if let cancel = cancels[index] {
            cancels[index] = nil
            list.append(cancel)
        } else {
            cancelNeeded[index] = true
        }
    }
}
