import Foundation

enum RemoteEndReason: String, Equatable, Sendable {
    case stopped, denied, expired, closed, replaced, error
}

enum RemoteInputResult: Equatable, Sendable {
    case sent, agentControls, unavailable
}

/// One Remote Control share: pairing, loopback server, tunnel, WebSocket stream and approval.
/// UI state and WebSocket protocol work run on the main actor; the listener's routing decisions
/// read a lock-protected snapshot of pairing, tunnel host and cookie.
@MainActor final class RemoteShareSession {
    enum State: Equatable {
        case startingTunnel
        case waitingForScan(qrURL: URL)
        case awaitingApproval(code: String)
        case live
        case ended(RemoteEndReason)
        case failed(String)
    }

    private struct Screen {
        let snapshot: Snapshot
        let appearance: RenderAppearance
    }

    /// State the server queue needs synchronously. Every mutation and read is locked because the
    /// main actor and the listener serialize pairing, tunnel host and WebSocket ownership differently.
    private final class SharedState: @unchecked Sendable {
        private let lock = NSLock()
        private var pairing: RemotePairing?
        private var tunnelHost: String?
        private var cookie: String?
        private var assets: ((String) -> Data?)?
        private var websocket: ConnectionID?

        func setAssets(_ assets: @escaping (String) -> Data?) {
            lock.lock(); defer { lock.unlock() }
            self.assets = assets
        }

        func setPairing(_ pairing: RemotePairing) {
            lock.lock(); defer { lock.unlock() }
            self.pairing = pairing
        }

        func takeQRToken() -> String? {
            lock.lock(); defer { lock.unlock() }
            return pairing?.takeQRToken()
        }

        func setTunnelHost(_ host: String) {
            lock.lock(); defer { lock.unlock() }
            tunnelHost = host
        }

        func host() -> String? {
            lock.lock(); defer { lock.unlock() }
            return tunnelHost
        }

        func currentCode() -> String? {
            lock.lock(); defer { lock.unlock() }
            return pairing?.code
        }

        func asset(_ name: String) -> Data? {
            lock.lock(); defer { lock.unlock() }
            return assets?(name)
        }

        func redeem(token: String) -> RemotePairing.Redeem {
            lock.lock(); defer { lock.unlock() }
            guard let pairing else { return .invalid }
            let result = pairing.redeem(token)
            if case let .paired(cookie, _, _) = result { self.cookie = cookie }
            return result
        }

        func consumeTicket(_ ticket: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return pairing?.consumeTicket(ticket) ?? false
        }

        func authenticate(cookie: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return pairing?.authenticate(cookie: cookie) ?? false
        }

        func authenticateStoredCookie() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let pairing, let cookie else { return false }
            return pairing.authenticate(cookie: cookie)
        }

        func touch() {
            lock.lock(); defer { lock.unlock() }
            pairing?.touch()
        }

        func revoke() {
            lock.lock(); defer { lock.unlock() }
            pairing?.revoke()
            cookie = nil
            tunnelHost = nil
            websocket = nil
        }

        func setWebSocket(_ id: ConnectionID?) {
            lock.lock(); defer { lock.unlock() }
            websocket = id
        }

        func clearWebSocket(_ id: ConnectionID) {
            lock.lock(); defer { lock.unlock() }
            if websocket == id { websocket = nil }
        }

        func hasWebSocket() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return websocket != nil
        }
    }

    private static let ackTimeout: TimeInterval = 15
    private static let ackGiveUpTimeout: TimeInterval = 60
    private static let tunnelReadyTimeout: TimeInterval = 90
    private static let maxPasteBytes = 16_384
    private static let maxHistoryBytes = 16_384
    private static let maxPastesPerSecond = 2
    private static let historyInterval: TimeInterval = 2
    private let tunnel: RemoteTunnel
    private let readiness: RemoteTunnelReadiness
    private let input: (String, Bool) -> RemoteInputResult
    private let history: () -> String?
    private let now: () -> Date
    private let shared = SharedState()
    private let server: RemoteLoopbackServer

    private(set) var state: State = .startingTunnel {
        didSet { if state != oldValue { onChange?(state) } }
    }
    var onChange: ((State) -> Void)?

    private var started = false
    private var finished = false
    private var readinessGeneration = 0
    private var scanDeadline: Date?
    private var pairedAt: Date?
    private var expiryTask: Task<Void, Never>?
    private var helloTask: Task<Void, Never>?
    private var websocketID: ConnectionID?
    private var helloReceived = false
    private var latestScreen: Screen?
    private var screenVersion = 0
    private var nextSeq = 1
    private var acked: (seq: Int, rows: RemoteScreenRows)?
    private var inFlight: (seq: Int, version: Int, sentAt: Date, rows: RemoteScreenRows)?
    private var unackedSince: Date?
    private var inputTimes: [Date] = []
    private var rateNoticeSent = false
    private var pasteTimes: [Date] = []
    private var pasteNoticeSent = false
    private var lastHistoryAt: Date?
    private var historyRateNoticeSent = false
    private var waitingHistoryNotice: (number: Int, task: Task<Void, Never>)?
    private var scrollbackPaused = false
    private var scrollbackPauseNoticeSent = false
    private var malformedCount = 0
    private var resyncCount = 0

    init(tunnel: RemoteTunnel,
         assets: @escaping (String) -> Data?,
         input: @escaping (String, Bool) -> RemoteInputResult,
         history: @escaping () -> String?,
         now: @escaping () -> Date = Date.init,
         readiness: RemoteTunnelReadiness = RemoteTunnelProbe()) {
        self.tunnel = tunnel
        self.readiness = readiness
        self.input = input
        self.history = history
        self.now = now
        self.server = RemoteLoopbackServer()
        shared.setAssets(assets)
        server.setDelegate(self)
    }

    func start() {
        guard !started, !finished else { return }
        started = true
        guard shared.asset("index.html") != nil, shared.asset("remote.js") != nil else {
            finished = true
            setState(.failed("This build does not include the Remote Control phone page."))
            return
        }
        setState(.startingTunnel)
        server.start { [weak self] result in
            remoteOnMain { [weak self] in self?.serverReady(result) }
        }
    }

    func allow() {
        guard isAwaitingApproval else { return }
        setState(.live)
        sendScreenIfPossible()
    }

    func deny() {
        end(.denied)
    }

    func stop() {
        end(.stopped)
    }

    func stopForTermination() {
        end(.stopped, terminating: true)
    }

    func end(_ reason: RemoteEndReason, terminating: Bool = false) {
        guard !finished else { return }
        finished = true
        if let id = websocketID {
            server.send(RemoteScreen.message("end", ["reason": reason.rawValue]), on: id)
            server.close(id, code: 1000, reason: "")
        }
        stopRuntime(terminating: terminating)
        websocketID = nil
        helloReceived = false
        acked = nil
        inFlight = nil
        unackedSince = nil
        setState(.ended(reason))
    }

    func updateScreen(_ snapshot: Snapshot, appearance: RenderAppearance) {
        guard !finished else { return }
        if snapshot.offset > 0 {
            scrollbackPaused = true
            if state == .live, !scrollbackPauseNoticeSent, helloReceived, let id = websocketID {
                scrollbackPauseNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "The Mac is showing scrollback. The phone view is paused."]), on: id)
            }
            return
        }
        scrollbackPaused = false
        scrollbackPauseNoticeSent = false
        screenVersion &+= 1
        latestScreen = Screen(snapshot: snapshot, appearance: appearance)
        sendScreenIfPossible()
    }

    // MARK: Tunnel and server lifecycle

    private func serverReady(_ result: Result<UInt16, Error>) {
        guard !finished else { return }
        switch result {
        case .failure(let error):
            fail("Could not start the local remote-control server: \(error.localizedDescription)")
        case .success(let port):
            startExpiryTimer()
            tunnel.start(port: port, ready: { [weak self] result in
                remoteOnMain { [weak self] in self?.tunnelReady(result) }
            }, exited: { [weak self] _ in
                remoteOnMain { [weak self] in self?.tunnelExited() }
            })
        }
    }

    private func tunnelExited() {
        guard !finished else { return }
        fail("The Cloudflare tunnel stopped. Try again.")
    }

    private func tunnelReady(_ result: Result<URL, Error>) {
        guard !finished else {
            if case .success = result { tunnel.stop() }
            return
        }
        switch result {
        case .failure(let error):
            fail((error as? RemoteTunnelError)?.errorDescription ?? error.localizedDescription)
        case .success(let url):
            guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
                  let host = url.host, !host.isEmpty else {
                fail("The tunnel reported an invalid URL.")
                return
            }
            // The tunnel accepts requests for this host while the readiness probe runs; the QR
            // code and pairing secrets do not exist until the readiness probe succeeds.
            shared.setTunnelHost(host)
            readinessGeneration &+= 1
            let generation = readinessGeneration
            readiness.waitUntilReachable(host: host, timeout: Self.tunnelReadyTimeout) { [weak self] reachable in
                remoteOnMain { [weak self] in
                    self?.tunnelReachability(reachable, generation: generation)
                }
            }
        }
    }

    private func tunnelReachability(_ reachable: Bool, generation: Int) {
        guard !finished, generation == readinessGeneration, state == .startingTunnel else { return }
        guard reachable else {
            fail("Cloudflare did not publish the tunnel address in time. Try again.")
            return
        }
        let pairing: RemotePairing
        do {
            pairing = try RemotePairing(now: now)
        } catch {
            fail("Could not create pairing secrets.")
            return
        }
        shared.setPairing(pairing)
        scanDeadline = now().addingTimeInterval(RemotePairing.tokenTTL)
        guard let host = shared.host(),
              let token = shared.takeQRToken(),
              let qrURL = URL(string: "https://\(host)/#\(token)") else {
            fail("Could not build the pairing URL.")
            return
        }
        setState(.waitingForScan(qrURL: qrURL))
    }

    private func fail(_ message: String) {
        guard !finished else { return }
        finished = true
        stopRuntime()
        websocketID = nil
        helloReceived = false
        acked = nil
        inFlight = nil
        unackedSince = nil
        setState(.failed(message))
    }

    private func stopRuntime(terminating: Bool = false) {
        readinessGeneration &+= 1
        readiness.cancel()
        expiryTask?.cancel()
        expiryTask = nil
        helloTask?.cancel()
        helloTask = nil
        inputTimes.removeAll()
        rateNoticeSent = false
        pasteTimes.removeAll()
        pasteNoticeSent = false
        lastHistoryAt = nil
        resetHistoryNotices()
        scrollbackPaused = false
        scrollbackPauseNoticeSent = false
        pairedAt = nil
        shared.revoke()
        if terminating {
            tunnel.stopForTermination()
        } else {
            tunnel.stop()
        }
        server.stop()
    }

    private func setState(_ next: State) {
        if state != next { state = next }
    }

    private var isAwaitingApproval: Bool {
        if case .awaitingApproval = state { return true }
        return false
    }

    // MARK: Timers

    private func startExpiryTimer() {
        expiryTask?.cancel()
        expiryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.checkExpiry()
            }
        }
    }

    func checkExpiry() {
        guard !finished else { return }
        if let pairedAt, !helloReceived, !(now() < pairedAt.addingTimeInterval(RemotePairing.ticketTTL)) {
            end(.expired)
            return
        }
        switch state {
        case .waitingForScan:
            if let scanDeadline, !(now() < scanDeadline) {
                end(.expired)
                return
            }
        case .awaitingApproval, .live:
            if !shared.authenticateStoredCookie() {
                end(.expired)
                return
            }
        default:
            break
        }
        if let inFlight {
            let currentTime = now()
            if currentTime.timeIntervalSince(unackedSince ?? inFlight.sentAt) >= Self.ackGiveUpTimeout {
                end(.error)
                return
            }
            if currentTime.timeIntervalSince(inFlight.sentAt) > Self.ackTimeout {
                resendLatestScreenFull()
            }
        }
    }

    private func startHelloDeadline(_ id: ConnectionID) {
        helloTask?.cancel()
        helloTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard !self.finished, !self.helloReceived, self.websocketID == id else { return }
            self.server.close(id, code: 1008, reason: "hello required")
        }
    }

    // MARK: WebSocket protocol

    private func receive(_ text: String, on id: ConnectionID) {
        guard !finished, websocketID == id else { return }
        if !helloReceived {
            guard let object = Self.parseObject(text), object["t"] as? String == "hello",
                  let ticket = object["ticket"] as? String, shared.consumeTicket(ticket) else {
                server.close(id, code: 1008, reason: "hello required")
                return
            }
            helloTask?.cancel()
            helloTask = nil
            helloReceived = true
            afterHello(id)
            return
        }
        guard let object = Self.parseObject(text) else {
            malformed(id)
            return
        }
        switch object["t"] as? String {
        case "hello":
            malformed(id)
        case "input":
            handleInput(object, id: id)
        case "history":
            handleHistory(object, id: id)
        case "paste":
            handlePaste(object, id: id)
        case "ping":
            shared.touch()
            send(RemoteScreen.message("pong"), on: id)
        case "ack":
            if let seq = Self.jsonInt(object["seq"]) {
                handleAck(seq)
            } else {
                malformed(id)
            }
        case "resync":
            handleResync(id)
        default:
            malformed(id)
        }
    }

    private func afterHello(_ id: ConnectionID) {
        if state == .live {
            sendScreenIfPossible()
            return
        }
        guard let code = shared.currentCode() else {
            server.close(id, code: 1008, reason: "no session")
            return
        }
        setState(.awaitingApproval(code: code))
        send(RemoteScreen.message("pending", ["code": code]), on: id)
    }

    private func handleInput(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let data = object["data"] as? String else {
            malformed(id)
            return
        }
        guard !data.isEmpty, data.utf8.count <= 4096 else {
            malformed(id)
            return
        }
        guard takeInputRateSlot(id) else { return }
        sendInputResult(input(data, false), id: id)
    }

    private func handlePaste(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let data = object["data"] as? String else {
            malformed(id)
            return
        }
        guard !data.isEmpty, data.utf8.count <= Self.maxPasteBytes, !data.utf8.contains(0) else {
            malformed(id)
            return
        }
        let current = now()
        guard pasteWindowHasRoom(current) else {
            if !pasteNoticeSent {
                pasteNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "Paste is limited to 2 per second."]), on: id)
            }
            return
        }
        guard inputWindowHasRoom(current) else {
            if !rateNoticeSent {
                rateNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "Input is arriving too fast; some input was dropped."]), on: id)
            }
            return
        }
        pasteTimes.append(current)
        pasteNoticeSent = false
        inputTimes.append(current)
        rateNoticeSent = false
        sendInputResult(input(data, true), id: id)
    }

    private func handleHistory(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        // Older pages omit the number. Reject an invalid supplied number before reading the pane.
        let number = Self.jsonInt(object["historyId"])
        guard object["historyId"] == nil || (number ?? 0) > 0 else { malformed(id); return }
        let current = now()
        if let last = lastHistoryAt, current.timeIntervalSince(last) < Self.historyInterval {
            limitHistory(number, on: id)
            return
        }
        lastHistoryAt = current
        resetHistoryNotices()
        guard let text = history() else {
            sendHistory("notice", "History is not available.", number, on: id)
            return
        }
        sendHistory("history", Self.boundedHistory(text), number, on: id)
    }

    private func sendHistory(_ type: String, _ text: String, _ number: Int?, on id: ConnectionID) {
        var fields: [String: Any] = ["text": text]
        if let number { fields["historyId"] = number }
        send(RemoteScreen.message(type, fields), on: id)
    }

    private func resetHistoryNotices() {
        historyRateNoticeSent = false
        waitingHistoryNotice?.task.cancel()
        waitingHistoryNotice = nil
    }

    private func limitHistory(_ number: Int?, on id: ConnectionID) {
        let text = "History is limited to one request every 2 seconds."
        guard historyRateNoticeSent else {
            historyRateNoticeSent = true
            sendHistory("notice", text, number, on: id)
            return
        }
        // A stalled link can deliver several retries at once. Keep only the newest
        // refusal and never schedule another read of the terminal.
        guard let number else { return }
        if waitingHistoryNotice != nil {
            waitingHistoryNotice?.number = number
            return
        }
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.historyInterval)) } catch { return }
            guard !Task.isCancelled, let self, let latest = self.waitingHistoryNotice?.number else { return }
            self.waitingHistoryNotice = nil
            guard !self.finished, self.state == .live, self.helloReceived, self.websocketID == id else { return }
            guard self.shared.authenticateStoredCookie() else { self.end(.expired); return }
            self.sendHistory("notice", text, latest, on: id)
        }
        waitingHistoryNotice = (number, task)
    }

    private func takeInputRateSlot(_ id: ConnectionID) -> Bool {
        let current = now()
        guard inputWindowHasRoom(current) else {
            if !rateNoticeSent {
                rateNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "Input is arriving too fast; some input was dropped."]), on: id)
            }
            return false
        }
        inputTimes.append(current)
        rateNoticeSent = false
        return true
    }

    // Dates are compared with `<` only: Foundation's `Date` `>`, `>=` and `<=` are strong symbols that the macOS 27.0
    // CI runners lack, so a test bundle referencing them fails to load there.
    private func inputWindowHasRoom(_ current: Date) -> Bool {
        let cutoff = current.addingTimeInterval(-1)
        if let keep = inputTimes.firstIndex(where: { cutoff < $0 }) {
            if keep > 0 { inputTimes.removeFirst(keep) }
        } else {
            inputTimes.removeAll()
        }
        return inputTimes.count < 64
    }

    private func pasteWindowHasRoom(_ current: Date) -> Bool {
        let cutoff = current.addingTimeInterval(-1)
        if let keep = pasteTimes.firstIndex(where: { cutoff < $0 }) {
            if keep > 0 { pasteTimes.removeFirst(keep) }
        } else {
            pasteTimes.removeAll()
        }
        return pasteTimes.count < Self.maxPastesPerSecond
    }

    private func sendInputResult(_ result: RemoteInputResult, id: ConnectionID) {
        switch result {
        case .sent:
            break
        case .agentControls:
            send(RemoteScreen.message("notice", ["text": "An agent controls this terminal. Input was not sent."]), on: id)
        case .unavailable:
            send(RemoteScreen.message("notice", ["text": "The terminal is not available."]), on: id)
        }
    }

    /// Keep the newest characters that fit in 16 KiB, never splitting a scalar or grapheme cluster.
    private static func boundedHistory(_ text: String) -> String {
        guard text.utf8.count > maxHistoryBytes else { return text }
        var kept: [Character] = []
        var bytes = 0
        for character in text.reversed() {
            let count = String(character).utf8.count
            if bytes + count > maxHistoryBytes { break }
            bytes += count
            kept.append(character)
        }
        return String(kept.reversed())
    }

    private func handleAck(_ seq: Int) {
        guard let current = inFlight, current.seq == seq else { return }
        inFlight = nil
        acked = (seq, current.rows)
        unackedSince = nil
        if screenVersion > current.version { sendScreenIfPossible() }
    }

    private func handleResync(_ id: ConnectionID) {
        resyncCount += 1
        if resyncCount > 10 {
            server.close(id, code: 1008, reason: "resync")
            return
        }
        acked = nil
        inFlight = nil
        sendScreenIfPossible()
    }

    /// A missing ack resends the latest screen as a full frame instead of ending the share.
    private func resendLatestScreenFull() {
        guard state == .live, helloReceived, websocketID != nil, latestScreen != nil else { return }
        acked = nil
        inFlight = nil
        sendScreenIfPossible()
    }

    private func sendScreenIfPossible() {
        guard state == .live else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard !scrollbackPaused else {
            if !scrollbackPauseNoticeSent, helloReceived, let id = websocketID {
                scrollbackPauseNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "The Mac is showing scrollback. The phone view is paused."]), on: id)
            }
            return
        }
        guard helloReceived, inFlight == nil, let id = websocketID, let screen = latestScreen else { return }
        let rows = RemoteScreen.encodedRows(screen.snapshot, appearance: screen.appearance)
        if let acked, RemoteScreen.isUnchanged(rows, from: acked.rows) { return }
        let seq = nextSeq
        let data: Data
        if let acked {
            data = RemoteScreen.frame(rows, seq: seq, base: acked.rows, baseSeq: acked.seq)
        } else {
            data = RemoteScreen.frame(rows, seq: seq, base: nil, baseSeq: 0)
        }
        nextSeq += 1
        let sentAt = now()
        inFlight = (seq, screenVersion, sentAt, rows)
        if unackedSince == nil { unackedSince = sentAt }
        send(data, on: id)
    }

    private func malformed(_ id: ConnectionID) {
        malformedCount += 1
        if malformedCount >= 20 {
            server.close(id, code: 1008, reason: "malformed")
        }
    }

    private func send(_ data: Data, on id: ConnectionID) {
        server.send(data, on: id)
    }

    private func webSocketOpened(_ id: ConnectionID) {
        guard !finished else {
            server.close(id, code: 1000, reason: "")
            return
        }
        websocketID = id
        helloReceived = false
        malformedCount = 0
        resyncCount = 0
        pasteTimes.removeAll()
        pasteNoticeSent = false
        lastHistoryAt = nil
        resetHistoryNotices()
        acked = nil
        inFlight = nil
        unackedSince = nil
        startHelloDeadline(id)
    }

    private func webSocketClosed(_ id: ConnectionID) {
        guard !finished, websocketID == id else { return }
        websocketID = nil
        helloReceived = false
        helloTask?.cancel()
        helloTask = nil
        acked = nil
        inFlight = nil
        unackedSince = nil
        end(.closed)
    }

    private func didPair() {
        guard !finished else { return }
        pairedAt = now()
    }

    private static func parseObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any] else { return nil }
        return object
    }

    private static func jsonInt(_ value: Any?) -> Int? {
        guard let value, let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double,
              double >= -9_007_199_254_740_991, double <= 9_007_199_254_740_991 else { return nil }
        return Int(double)
    }
}

// MARK: - Loopback server routing

extension RemoteShareSession: RemoteLoopbackServerDelegate {
    nonisolated func handle(request: RemoteHTTPRequest) -> Data {
        if RemoteWebSocket.isUpgrade(request) { return handleRejectedUpgrade(request) }
        let requireOrigin = request.method == "POST"
        guard let host = shared.host(),
              RemotePairing.allowsRequest(host: request.headers["host"], origin: request.headers["origin"],
                                          tunnelHost: host, requireOrigin: requireOrigin) else {
            return remoteForbidden()
        }
        switch (request.method, request.path) {
        case ("GET", "/"):
            return assetResponse("index.html", contentType: "text/html; charset=utf-8")
        case ("GET", "/remote.js"):
            return assetResponse("remote.js", contentType: "text/javascript; charset=utf-8")
        case ("GET", "/ready"):
            return RemoteHTTP.response(status: 204, reason: "No Content", contentType: nil, body: Data())
        case ("POST", "/pair"):
            return handlePair(request)
        default:
            return remotePlainResponse(status: 404, reason: "Not Found", body: "Not Found\n")
        }
    }

    nonisolated func shouldUpgrade(request: RemoteHTTPRequest) -> Bool {
        guard RemoteWebSocket.isUpgrade(request),
              let host = shared.host(),
              RemotePairing.allowsRequest(host: request.headers["host"], origin: request.headers["origin"],
                                          tunnelHost: host, requireOrigin: true),
              let cookie = RemotePairing.cookieValue(named: RemotePairing.cookieName, in: request.headers["cookie"]),
              shared.authenticate(cookie: cookie),
              !shared.hasWebSocket() else { return false }
        return true
    }

    nonisolated func didOpenWebSocket(id: ConnectionID) {
        shared.setWebSocket(id)
        remoteOnMain { [weak self] in self?.webSocketOpened(id) }
    }

    nonisolated func didReceiveText(id: ConnectionID, _ text: String) {
        remoteOnMain { [weak self] in self?.receive(text, on: id) }
    }

    nonisolated func didCloseWebSocket(id: ConnectionID) {
        shared.clearWebSocket(id)
        remoteOnMain { [weak self] in self?.webSocketClosed(id) }
    }

    private nonisolated func handleRejectedUpgrade(_ request: RemoteHTTPRequest) -> Data {
        guard let host = shared.host(),
              RemotePairing.allowsRequest(host: request.headers["host"], origin: request.headers["origin"],
                                          tunnelHost: host, requireOrigin: true) else {
            return remoteForbidden()
        }
        guard let cookie = RemotePairing.cookieValue(named: RemotePairing.cookieName, in: request.headers["cookie"]),
              shared.authenticate(cookie: cookie) else {
            return remotePlainResponse(status: 401, reason: "Unauthorized", body: "Unauthorized\n")
        }
        if shared.hasWebSocket() {
            return remotePlainResponse(status: 409, reason: "Conflict", body: "Conflict\n")
        }
        return remotePlainResponse(status: 400, reason: "Bad Request", body: "Bad Request\n")
    }

    private nonisolated func handlePair(_ request: RemoteHTTPRequest) -> Data {
        let contentType = (request.headers["content-type"] ?? "").lowercased()
        guard contentType.hasPrefix("application/json") else {
            return remotePlainResponse(status: 415, reason: "Unsupported Media Type", body: "Unsupported Media Type\n")
        }
        guard let raw = try? JSONSerialization.jsonObject(with: request.body),
              let object = raw as? [String: Any],
              let token = object["token"] as? String else {
            return remoteJSONError(status: 401, reason: "Unauthorized", error: "invalid or expired")
        }
        switch shared.redeem(token: token) {
        case let .paired(cookie, ticket, code):
            remoteOnMain { [weak self] in self?.didPair() }
            let body = remoteJSON(["ticket": ticket, "code": code])
            return RemoteHTTP.response(status: 200, reason: "OK", contentType: "application/json", body: body,
                                       extraHeaders: [("Set-Cookie", RemotePairing.setCookieHeader(value: cookie))])
        case .invalid:
            return remoteJSONError(status: 401, reason: "Unauthorized", error: "invalid or expired")
        case .rateLimited:
            return remoteJSONError(status: 429, reason: "Too Many Requests", error: "too many attempts")
        }
    }

    private nonisolated func assetResponse(_ name: String, contentType: String) -> Data {
        guard let data = shared.asset(name) else {
            return remotePlainResponse(status: 503, reason: "Service Unavailable", body: "Remote client is not bundled in this build")
        }
        return RemoteHTTP.response(status: 200, reason: "OK", contentType: contentType, body: data)
    }
}

/// Queue server and tunnel events in order on the main actor instead of spawning unrelated tasks.
private func remoteOnMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated { body() }
    }
}

private func remoteJSON(_ object: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

private func remoteJSONError(status: Int, reason: String, error: String) -> Data {
    RemoteHTTP.response(status: status, reason: reason, contentType: "application/json", body: remoteJSON(["error": error]))
}

private func remotePlainResponse(status: Int, reason: String, body: String) -> Data {
    RemoteHTTP.response(status: status, reason: reason, contentType: "text/plain; charset=utf-8", body: Data(body.utf8))
}

private func remoteForbidden() -> Data {
    remotePlainResponse(status: 403, reason: "Forbidden", body: "Forbidden\n")
}
