import Foundation

/// Why a share is still waiting for its address. Cleared in every state except publishing.
enum RemoteWaitProblem: Equatable {
    case notConnected
    case unpublished
    case dnsUnreachable
    case notAnswering

    init(_ wait: RemoteTunnelWait) {
        switch wait {
        case .unpublished: self = .unpublished
        case .dnsUnreachable: self = .dnsUnreachable
        case .notAnswering: self = .notAnswering
        }
    }

    /// The sentence for a problem that is not simply "still unpublished".
    var detail: String? {
        switch self {
        case .notConnected:
            return "cloudflared can't connect to Cloudflare. A firewall or VPN may be blocking port 7844."
        case .dnsUnreachable:
            return "AkiTTY can't look up the address. A firewall or VPN may be blocking DNS lookups."
        case .notAnswering:
            return "The address exists, but it doesn't reach this Mac yet."
        case .unpublished:
            return nil
        }
    }
}

enum RemoteEndReason: String, Equatable, Sendable {
    case stopped, denied, expired, closed, replaced, error
}

enum RemoteInputResult: Equatable, Sendable {
    case sent, agentControls, pendingReview, unavailable
}

/// One terminal pane shared with the phone. `input` receives `(text, isPaste)`.
struct RemoteSharedPane {
    let id: String
    let isSSH: Bool
    let input: (String, Bool) -> RemoteInputResult
    typealias HistoryReply = @MainActor @Sendable (String?) -> Void
    typealias HistoryReader = @MainActor (@escaping HistoryReply) -> Void
    let readHistory: HistoryReader

    init(id: String, isSSH: Bool = false, input: @escaping (String, Bool) -> RemoteInputResult, readHistory: @escaping HistoryReader) {
        self.id = id
        self.isSSH = isSSH
        self.input = input
        self.readHistory = readHistory
    }

    init(id: String, input: @escaping (String, Bool) -> RemoteInputResult, history: @escaping () -> String?) {
        self.init(id: id, input: input, readHistory: { reply in reply(history()) })
    }
}

/// How a share reaches the phone: a temporary Cloudflare address on any loopback port, or the
/// user's own hostname, on a fixed port when the tunnel's service URL is kept in the dashboard.
struct RemoteRoute: Equatable {
    var port: UInt16?
    var readyTimeout: TimeInterval
    var unreachableMessage: String
    var hostname: String?

    static let temporary = RemoteRoute(
        port: nil,
        readyTimeout: 1800,
        unreachableMessage: "Cloudflare did not publish the tunnel address within 30 minutes. Try again."
    )

    /// The failure sentence for a wait that ran out. Unpublished keeps the route's own sentence,
    /// and a named host that merely is not answering does too. The other problems name themselves.
    func failureText(for problem: RemoteWaitProblem?) -> String {
        switch problem {
        case .notConnected, .dnsUnreachable:
            return problem?.detail ?? unreachableMessage
        case .notAnswering where hostname == nil:
            return RemoteWaitProblem.notAnswering.detail ?? unreachableMessage
        case .notAnswering, .unpublished, nil:
            return unreachableMessage
        }
    }

    static func named(_ hostname: String, anyPort: Bool = false) -> RemoteRoute {
        RemoteRoute(
            port: anyPort ? nil : RemoteNamedTunnel.servicePort,
            readyTimeout: 60,
            unreachableMessage: anyPort
                ? "\(hostname) did not answer. Try again, or remove the address in Settings → Remote Control and set it up again."
                : "\(hostname) did not answer. In the Cloudflare dashboard, check that this tunnel publishes it with the service \(RemoteNamedTunnel.serviceURL).",
            hostname: hostname
        )
    }

    var portInUseMessage: String? {
        guard port != nil, let hostname else { return nil }
        return "Port \(RemoteNamedTunnel.servicePort) is in use by another app. Remote Control needs it for \(hostname)."
    }
}

/// One Remote Control share: pairing, loopback server, tunnel, WebSocket stream and approval.
/// UI state and WebSocket protocol work run on the main actor; the listener's routing decisions
/// read a lock-protected snapshot of pairing, tunnel host and cookie.
@MainActor final class RemoteShareSession {
    nonisolated static let maxPanes = 16
    nonisolated static let defaultPaneID = "1"

    enum State: Equatable {
        case startingTunnel
        case publishingAddress(since: Date)
        case waitingForScan(qrURL: URL)
        case awaitingApproval(code: String)
        case live
        case reconnecting(deadline: Date)
        case ended(RemoteEndReason)
        case failed(String)
    }

    private struct Screen {
        let snapshot: Snapshot
        let appearance: RenderAppearance
    }

    private final class PaneState {
        struct Metadata: Equatable {
            let title: String
            let agent: Bool
            let exited: Bool
        }

        let id: String
        let isSSH: Bool
        let input: (String, Bool) -> RemoteInputResult
        let readHistory: RemoteSharedPane.HistoryReader
        var screen: Screen?
        var screenVersion = 0
        var scrollbackPaused = false
        var scrollbackPauseNoticeSent = false
        var latestMetadata = Metadata(title: "", agent: false, exited: false)
        var reported: Metadata?

        init(_ pane: RemoteSharedPane) {
            id = pane.id
            isSSH = pane.isSSH
            input = pane.input
            readHistory = pane.readHistory
        }
    }

    private struct PanesMessage: Equatable {
        struct Item: Equatable {
            let id: String
            let title: String
            let agent: Bool
            let exited: Bool
        }
        let active: String
        let items: [Item]
        let request: Int?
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
        private var candidate: ConnectionID?
        private var allowsCandidate = false
        private var resumeToken: String?

        enum ConnectionRole {
            case owner, candidate, rejected
        }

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

        func openChannel(phoneNonce: String) -> (nonce: String, channel: RemoteSecureChannel)? {
            lock.lock(); defer { lock.unlock() }
            return pairing?.openChannel(phoneNonce: phoneNonce)
        }

        func setExtended(_ extended: Bool, now: () -> Date) -> Bool {
            lock.lock(); defer { lock.unlock() }
            // A delayed timer after wake must not let a longer limit revive an expired share.
            if let deadline = pairing?.endsAt, !(now() < deadline) { return false }
            pairing?.extended = extended
            return true
        }

        func endsAt() -> Date? {
            lock.lock(); defer { lock.unlock() }
            return pairing?.endsAt
        }

        func currentResumeToken() -> String? {
            lock.lock(); defer { lock.unlock() }
            return resumeToken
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

        func setResumeToken(_ token: String) {
            lock.lock(); defer { lock.unlock() }
            resumeToken = token
        }

        func matchesResumeToken(_ token: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let resumeToken else { return false }
            return RemotePairing.constantTimeTokenEqual(token, resumeToken)
        }

        func revoke() {
            lock.lock(); defer { lock.unlock() }
            pairing?.revoke()
            cookie = nil
            tunnelHost = nil
            websocket = nil
            candidate = nil
            allowsCandidate = false
            resumeToken = nil
        }

        func setAllowsCandidate(_ allowed: Bool) {
            lock.lock(); defer { lock.unlock() }
            allowsCandidate = allowed
            if !allowed { candidate = nil }
        }

        func canOpenWebSocket() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if websocket == nil { return candidate == nil }
            return allowsCandidate && candidate == nil
        }

        /// Atomically claims the owner or the single candidate slot for a newly upgraded socket.
        func attachWebSocket(_ id: ConnectionID) -> ConnectionRole {
            lock.lock(); defer { lock.unlock() }
            if websocket == nil {
                websocket = id
                return .owner
            }
            if allowsCandidate, candidate == nil {
                candidate = id
                return .candidate
            }
            return .rejected
        }

        func promoteToOwner(_ id: ConnectionID) {
            lock.lock(); defer { lock.unlock() }
            if candidate == id { candidate = nil }
            websocket = id
        }

        func clearWebSocket(_ id: ConnectionID) {
            lock.lock(); defer { lock.unlock() }
            if websocket == id { websocket = nil }
            if candidate == id { candidate = nil }
        }
    }

    private static let ackTimeout: TimeInterval = 15
    private static let ackGiveUpTimeout: TimeInterval = 60
    /// The shortest wait the phone is told, so a share about to end still allows a brief drop.
    private static let minimumGrace: TimeInterval = 120
    private static let livenessTimeout: TimeInterval = 45
    private static let maxPasteBytes = 16_384
    private static let maxHistoryBytes = 16_384
    private static let maxPastesPerSecond = 2
    private static let historyInterval: TimeInterval = 2
    private static let maxSelectsPerSecond = 4
    private static let lockedText = "Your Mac is locked. Input was not sent."
    private static let scrollbackPauseText = "The Mac is showing scrollback. The phone view is paused."
    private let tunnel: RemoteTunnel
    private let readiness: RemoteTunnelReadiness
    private let now: () -> Date
    private let route: RemoteRoute
    private let shared = SharedState()
    private let server: RemoteLoopbackServer

    private(set) var state: State = .startingTunnel {
        didSet {
            if state != oldValue {
                shared.setAllowsCandidate(Self.isResumable(state))
                onChange?(state)
            }
        }
    }
    var onChange: ((State) -> Void)?
    /// Fires when `waitProblem` changes, including when it is cleared.
    var onWaitProblem: (() -> Void)?
    /// Set only while the share is in `publishingAddress`.
    private(set) var waitProblem: RemoteWaitProblem?
    private var probeProblem: RemoteWaitProblem?
    private var tunnelRegistered = false
    private var registrationTask: Task<Void, Never>?
    private let pause: (TimeInterval) async -> Void
    /// How long publishing may run before a missing registration is reported as not connected.
    static let registrationGrace: TimeInterval = 15

    private var started = false
    private var finished = false
    private var readinessGeneration = 0
    private var scanDeadline: Date?
    private var pairedAt: Date?
    private var lastReceivedAt: Date?
    private var expiryTask: Task<Void, Never>?
    private var helloTasks: [ConnectionID: Task<Void, Never>] = [:]
    private var websocketID: ConnectionID?
    private var candidateID: ConnectionID?
    private var violationIDs: Set<ConnectionID> = []
    private var channels: [ConnectionID: RemoteSecureChannel] = [:]
    private var helloReceived = false
    private var resumeTokenSent = false
    private var announcedEnd: Date?
    private var paneOrder: [String] = []
    private var paneStates: [String: PaneState] = [:]
    private var lastPanesMessage: PanesMessage?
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
    private var selectionGeneration = 0
    private var selectionRequest: Int?
    private var lastPreviewAt: Date?
    private var encodingPreview = false
    private var selectTimes: [Date] = []
    private var selectNoticeSent = false
    private var malformedCount = 0
    private var resyncTimes: [Date] = []

    var paneIDs: [String] { paneOrder }
    private(set) var selectedPaneID: String?

    /// The user's choice to share for up to 72 hours, including while the Mac is locked.
    /// Off for every new share.
    var keepsConnected = false {
        didSet {
            guard keepsConnected != oldValue, !finished else { return }
            guard shared.setExtended(keepsConnected, now: now) else {
                end(.expired)
                return
            }
            // Going back to two hours can end an older share now.
            checkExpiry()
            guard !finished else { return }
            if case .reconnecting = state { setState(.reconnecting(deadline: reconnectDeadline())) }
            if resumeTokenSent, state == .live, helloReceived, let id = websocketID { sendResumeToken(id: id) }
        }
    }

    /// While the Mac is locked the phone can watch, but nothing it types reaches a shell.
    var viewOnly = false {
        didSet {
            guard viewOnly != oldValue, state == .live, helloReceived, let id = websocketID else { return }
            sendAccess(id: id)
        }
    }

    init(tunnel: RemoteTunnel,
         assets: @escaping (String) -> Data?,
         panes: [RemoteSharedPane],
         now: @escaping () -> Date = Date.init,
         readiness: RemoteTunnelReadiness = RemoteTunnelProbe(),
         route: RemoteRoute = .temporary,
         pause: @escaping (TimeInterval) async -> Void = { delay in
             try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
         }) {
        self.tunnel = tunnel
        self.readiness = readiness
        self.now = now
        self.route = route
        self.pause = pause
        self.server = RemoteLoopbackServer()
        self.selectedPaneID = nil
        self.shared.setAssets(assets)
        self.server.setDelegate(self)
        for pane in panes {
            guard self.paneStates[pane.id] == nil, self.paneOrder.count < Self.maxPanes else { continue }
            self.paneStates[pane.id] = PaneState(pane)
            self.paneOrder.append(pane.id)
        }
        self.selectedPaneID = self.paneOrder.first
        tunnel.observeRegistration { [weak self] in
            remoteOnMain { self?.tunnelDidRegister() }
        }
    }

    /// Existing single-pane initializer kept for tests/back-compat: one pane with id "1".
    convenience init(tunnel: RemoteTunnel,
                     assets: @escaping (String) -> Data?,
                     input: @escaping (String, Bool) -> RemoteInputResult,
                     history: @escaping () -> String?,
                     now: @escaping () -> Date = Date.init,
                     readiness: RemoteTunnelReadiness = RemoteTunnelProbe(),
                     route: RemoteRoute = .temporary,
                     pause: @escaping (TimeInterval) async -> Void = { delay in
                         try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                     }) {
        self.init(tunnel: tunnel, assets: assets,
                  panes: [RemoteSharedPane(id: Self.defaultPaneID, input: input, history: history)],
                  now: now, readiness: readiness, route: route, pause: pause)
    }

    @discardableResult
    func addPane(_ pane: RemoteSharedPane,
                 initial: (snapshot: Snapshot, appearance: RenderAppearance)? = nil) -> Bool {
        guard !finished, paneStates[pane.id] == nil, paneOrder.count < Self.maxPanes else { return false }
        let paneState = PaneState(pane)
        if let initial {
            paneState.latestMetadata = Self.metadata(for: initial.snapshot)
            if initial.snapshot.offset > 0 {
                paneState.scrollbackPaused = true
            } else {
                paneState.screenVersion &+= 1
                paneState.screen = Screen(snapshot: initial.snapshot, appearance: initial.appearance)
            }
        }
        paneStates[pane.id] = paneState
        paneOrder.append(pane.id)
        if selectedPaneID == nil {
            selectedPaneID = pane.id
            if state == .live, helloReceived, let id = websocketID {
                sendPanesIfNeeded(id: id)
                sendScreenIfPossible()
            }
        } else if state == .live, helloReceived, let id = websocketID {
            sendPanesIfNeeded(id: id)
        }
        return true
    }

    func removePane(id: String) {
        guard !finished, paneStates[id] != nil else { return }
        let wasSelected = selectedPaneID == id
        paneStates.removeValue(forKey: id)
        paneOrder.removeAll { $0 == id }
        if paneOrder.isEmpty {
            selectedPaneID = nil
            end(.stopped)
            return
        }
        if wasSelected {
            switchSelectedPane(to: paneOrder[0])
        } else if state == .live, helloReceived, let conn = websocketID {
            sendPanesIfNeeded(id: conn)
        }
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
        server.start(port: route.port) { [weak self] result in
            remoteOnMain { [weak self] in self?.serverReady(result) }
        }
    }

    func allow() {
        guard isAwaitingApproval else { return }
        setState(.live)
        lastReceivedAt = now()
        if let id = websocketID {
            sendResumeTokenIfNeeded(id: id)
            if viewOnly { sendAccess(id: id) }
            sendPanesIfNeeded(id: id)
        }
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
            send(RemoteScreen.message("end", ["reason": reason.rawValue]), on: id)
            server.close(id, code: 1000, reason: "")
        }
        stopRuntime(terminating: terminating)
        websocketID = nil
        helloReceived = false
        lastPanesMessage = nil
        acked = nil
        inFlight = nil
        unackedSince = nil
        setState(.ended(reason))
    }

    func updateScreen(_ snapshot: Snapshot, appearance: RenderAppearance,
                      pane paneID: String = RemoteShareSession.defaultPaneID) {
        guard !finished, let pane = paneStates[paneID] else { return }
        let isSelected = paneID == selectedPaneID
        // Metadata is recorded even while scrollback pauses the stream so title, agent and exit
        // state stay current on the phone pane list.
        pane.latestMetadata = Self.metadata(for: snapshot)
        if pane.reported != pane.latestMetadata, state == .live, helloReceived, let id = websocketID {
            sendPanesIfNeeded(id: id)
        }
        if snapshot.offset > 0 {
            pane.scrollbackPaused = true
            if isSelected, state == .live, !pane.scrollbackPauseNoticeSent, helloReceived, let id = websocketID {
                pane.scrollbackPauseNoticeSent = true
                send(RemoteScreen.message("notice", ["text": Self.scrollbackPauseText]), on: id)
            }
            return
        }
        pane.scrollbackPaused = false
        pane.scrollbackPauseNoticeSent = false
        pane.screenVersion &+= 1
        pane.screen = Screen(snapshot: snapshot, appearance: appearance)
        if isSelected {
            sendScreenIfPossible()
        }
    }

    // MARK: Tunnel and server lifecycle

    private func serverReady(_ result: Result<UInt16, Error>) {
        guard !finished else { return }
        switch result {
        case .failure(let error):
            if RemoteLoopbackServer.isAddressInUse(error), let message = route.portInUseMessage {
                fail(message)
            } else {
                fail("Could not start the local remote-control server: \(error.localizedDescription)")
            }
        case .success(let port):
            startExpiryTimer()
            tunnel.start(port: port, ready: { [weak self] result in
                remoteOnMain { [weak self] in self?.tunnelReady(result) }
            }, exited: { [weak self] reason in
                remoteOnMain { [weak self] in self?.tunnelExited(reason) }
            })
        }
    }

    private func tunnelExited(_ reason: RemoteTunnelError) {
        guard !finished else { return }
        fail(reason == .tokenRejected ? reason.localizedDescription : "The Cloudflare tunnel stopped. Try again.")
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
            // Keep the same hostname and cloudflared process for the whole wait so the address
            // counters are never reset by a retry.
            setState(.publishingAddress(since: now()))
            scheduleRegistrationCheck()
            readiness.waitUntilReachable(host: host, timeout: route.readyTimeout, progress: { [weak self] wait in
                remoteOnMain { [weak self] in self?.probeReported(wait, generation: generation) }
            }, completion: { [weak self] reachable in
                remoteOnMain { [weak self] in
                    self?.tunnelReachability(reachable, generation: generation)
                }
            })
        }
    }

    private func tunnelDidRegister() {
        tunnelRegistered = true
        refreshWaitProblem()
    }

    private func probeReported(_ wait: RemoteTunnelWait, generation: Int) {
        guard !finished, generation == readinessGeneration, case .publishingAddress = state else { return }
        probeProblem = RemoteWaitProblem(wait)
        refreshWaitProblem()
    }

    private func scheduleRegistrationCheck() {
        registrationTask?.cancel()
        registrationTask = Task { [weak self] in
            await self?.pause(Self.registrationGrace)
            guard !Task.isCancelled else { return }
            self?.refreshWaitProblem()
        }
    }

    /// notConnected wins until cloudflared registers. After that, the probe's last report is shown.
    private func refreshWaitProblem() {
        guard case .publishingAddress(let since) = state else {
            setWaitProblem(nil)
            return
        }
        if !tunnelRegistered, now().timeIntervalSince(since) >= Self.registrationGrace {
            setWaitProblem(.notConnected)
        } else {
            setWaitProblem(probeProblem)
        }
    }

    private func setWaitProblem(_ problem: RemoteWaitProblem?) {
        guard waitProblem != problem else { return }
        waitProblem = problem
        onWaitProblem?()
    }

    private func tunnelReachability(_ reachable: Bool, generation: Int) {
        guard !finished, generation == readinessGeneration, case .publishingAddress = state else { return }
        guard reachable else {
            fail(route.failureText(for: waitProblem))
            return
        }
        tunnel.discardStartupSecrets()
        let pairing: RemotePairing
        do {
            pairing = try RemotePairing(now: now)
        } catch {
            fail("Could not create pairing secrets.")
            return
        }
        pairing.extended = keepsConnected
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
        lastPanesMessage = nil
        acked = nil
        inFlight = nil
        unackedSince = nil
        setState(.failed(message))
    }

    private func stopRuntime(terminating: Bool = false) {
        readinessGeneration &+= 1
        registrationTask?.cancel()
        registrationTask = nil
        readiness.cancel()
        expiryTask?.cancel()
        expiryTask = nil
        for task in helloTasks.values { task.cancel() }
        helloTasks.removeAll()
        inputTimes.removeAll()
        rateNoticeSent = false
        pasteTimes.removeAll()
        pasteNoticeSent = false
        lastHistoryAt = nil
        resetHistoryNotices()
        selectTimes.removeAll()
        selectNoticeSent = false
        lastPanesMessage = nil
        for pane in paneStates.values {
            pane.scrollbackPaused = false
            pane.scrollbackPauseNoticeSent = false
        }
        pairedAt = nil
        lastReceivedAt = nil
        candidateID = nil
        violationIDs.removeAll()
        channels.removeAll()
        resumeTokenSent = false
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
        if case .publishingAddress = next {} else {
            probeProblem = nil
            setWaitProblem(nil)
        }
    }

    private var isAwaitingApproval: Bool {
        if case .awaitingApproval = state { return true }
        return false
    }

    private static func isResumable(_ state: State) -> Bool {
        switch state {
        case .live, .reconnecting: return true
        default: return false
        }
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
        if case .live = state, let lastReceivedAt {
            let elapsed = now().timeIntervalSince(lastReceivedAt)
            if elapsed >= Self.livenessTimeout {
                if let id = websocketID {
                    server.close(id, code: 1001, reason: "timeout")
                }
                enterReconnecting()
            }
        }
        switch state {
        case .waitingForScan:
            // Once the token is redeemed, the ticket TTL above replaces the QR code deadline.
            if pairedAt == nil, let scanDeadline, !(now() < scanDeadline) {
                end(.expired)
                return
            }
        case .awaitingApproval, .live:
            if !shared.authenticateStoredCookie() {
                end(.expired)
                return
            }
        case .reconnecting(let deadline):
            if !shared.authenticateStoredCookie() {
                end(.expired)
                return
            }
            if !(now() < deadline) {
                end(.closed)
                return
            }
        default:
            break
        }
        if let inFlight {
            let currentTime = now()
            if currentTime.timeIntervalSince(unackedSince ?? inFlight.sentAt) >= Self.ackGiveUpTimeout {
                if let id = websocketID { server.close(id, code: 1001, reason: "timeout") }
                enterReconnecting()
                return
            }
            if currentTime.timeIntervalSince(inFlight.sentAt) > Self.ackTimeout {
                resendLatestScreenFull()
            }
        }
    }

    private func startHelloDeadline(_ id: ConnectionID) {
        cancelHelloTask(id)
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.helloTasks.removeValue(forKey: id)
            guard !self.finished else { return }
            if self.candidateID == id {
                self.candidateID = nil
                self.shared.clearWebSocket(id)
                self.server.close(id, code: 1008, reason: "hello required")
                return
            }
            guard self.websocketID == id, !self.helloReceived else { return }
            if case .reconnecting = self.state {
                self.websocketID = nil
                self.lastReceivedAt = nil
                self.shared.clearWebSocket(id)
                self.server.close(id, code: 1008, reason: "hello required")
                return
            }
            self.closeWithPolicyViolation(id, reason: "hello required")
        }
        helloTasks[id] = task
    }

    private func cancelHelloTask(_ id: ConnectionID) {
        helloTasks.removeValue(forKey: id)?.cancel()
    }

    private func closeWithPolicyViolation(_ id: ConnectionID, reason: String) {
        violationIDs.insert(id)
        server.close(id, code: 1008, reason: reason)
    }

    private func resetRateLimits() {
        inputTimes.removeAll()
        rateNoticeSent = false
        pasteTimes.removeAll()
        pasteNoticeSent = false
        lastHistoryAt = nil
        resetHistoryNotices()
        selectTimes.removeAll()
        selectNoticeSent = false
    }

    private func enterReconnecting() {
        guard !finished else { return }
        if let id = websocketID { shared.clearWebSocket(id) }
        websocketID = nil
        helloReceived = false
        lastReceivedAt = nil
        acked = nil
        inFlight = nil
        unackedSince = nil
        lastPanesMessage = nil
        for pane in paneStates.values {
            pane.reported = nil
            pane.scrollbackPauseNoticeSent = false
        }
        resetRateLimits()
        setState(.reconnecting(deadline: reconnectDeadline()))
    }

    private func reconnectDeadline() -> Date {
        shared.endsAt() ?? now()
    }

    // MARK: WebSocket protocol

    /// The only plaintext a socket carries: each side's nonce, once, before anything else.
    private func receiveKey(_ text: String, on id: ConnectionID) {
        guard !finished, candidateID == id || websocketID == id else { return }
        guard channels[id] == nil, let object = Self.parseObject(text), object["t"] as? String == "key",
              Self.jsonInt(object["v"]) == 1, let phoneNonce = object["nonce"] as? String,
              let opened = shared.openChannel(phoneNonce: phoneNonce) else {
            rejectFrame(on: id)
            return
        }
        channels[id] = opened.channel
        server.send(RemoteScreen.message("key", ["v": 1, "nonce": opened.nonce]), as: .text, on: id)
    }

    private func receiveSealed(_ data: Data, on id: ConnectionID) {
        guard !finished, candidateID == id || websocketID == id else { return }
        guard let message = channels[id]?.open(data), let text = String(data: message, encoding: .utf8) else {
            rejectFrame(on: id)
            return
        }
        receive(text, on: id)
    }

    /// A frame the phone's page did not seal. A live phone reconnects with new keys, so damage in
    /// transit does not end its share.
    private func rejectFrame(on id: ConnectionID) {
        channels.removeValue(forKey: id)
        server.close(id, code: 1002, reason: "")
    }

    private func receive(_ text: String, on id: ConnectionID) {
        guard !finished else { return }
        if candidateID == id {
            handleCandidateText(text, on: id)
            return
        }
        guard websocketID == id else { return }
        lastReceivedAt = now()
        if !helloReceived {
            guard let object = Self.parseObject(text), handleHello(object, id: id) else {
                closeWithPolicyViolation(id, reason: "hello required")
                return
            }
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
        case "preview":
            handlePreview(object, id: id)
        case "select":
            handleSelect(object, id: id)
        case "ping":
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

    /// A candidate socket is only allowed to carry a resume hello; anything else closes it.
    private func handleCandidateText(_ text: String, on id: ConnectionID) {
        guard let object = Self.parseObject(text),
              object["t"] as? String == "hello",
              Self.jsonInt(object["v"]) == 2,
              object["ticket"] == nil,
              let token = object["resume"] as? String,
              acceptResumeHello(token: token, id: id, candidate: true) else {
            if candidateID == id {
                candidateID = nil
                shared.clearWebSocket(id)
                cancelHelloTask(id)
            }
            server.close(id, code: 1008, reason: "hello required")
            return
        }
    }

    private func handleHello(_ object: [String: Any], id: ConnectionID) -> Bool {
        guard object["t"] as? String == "hello", Self.jsonInt(object["v"]) == 2 else { return false }
        let ticket = object["ticket"]
        let resume = object["resume"]
        guard (ticket != nil) != (resume != nil) else { return false }
        if let ticket {
            guard let value = ticket as? String, shared.consumeTicket(value) else { return false }
            completeTicketHello(id)
            return true
        }
        guard let value = resume as? String else { return false }
        return acceptResumeHello(token: value, id: id, candidate: false)
    }

    private func completeTicketHello(_ id: ConnectionID) {
        cancelHelloTask(id)
        helloReceived = true
        pairedAt = nil
        lastReceivedAt = now()
        afterHello(id)
    }

    private func acceptResumeHello(token: String, id: ConnectionID, candidate: Bool) -> Bool {
        guard Self.isResumable(state) else { return false }
        let length = token.utf8.count
        guard length >= 1, length <= 128 else { return false }
        guard shared.matchesResumeToken(token), shared.authenticateStoredCookie() else { return false }
        completeResumeHello(id: id, candidate: candidate)
        return true
    }

    private func completeResumeHello(id: ConnectionID, candidate: Bool) {
        cancelHelloTask(id)
        let oldOwner = websocketID.flatMap { $0 == id ? nil : $0 }
        shared.promoteToOwner(id)
        if candidate { candidateID = nil }
        websocketID = id
        helloReceived = true
        pairedAt = nil
        lastReceivedAt = now()
        malformedCount = 0
        resyncTimes.removeAll()
        selectionRequest = nil
        acked = nil
        inFlight = nil
        unackedSince = nil
        lastPanesMessage = nil
        for pane in paneStates.values {
            pane.reported = nil
            pane.scrollbackPauseNoticeSent = false
        }
        if let oldOwner {
            server.close(oldOwner, code: 1000, reason: "replaced")
        }
        setState(.live)
        send(RemoteScreen.message("resumed"), on: id)
        if viewOnly { sendAccess(id: id) }
        if announcedEnd != shared.endsAt() { sendResumeToken(id: id) }
        sendPanesIfNeeded(id: id, force: true)
        sendScreenIfPossible()
    }

    private func sendResumeTokenIfNeeded(id: ConnectionID) {
        guard state == .live, helloReceived, websocketID == id, !resumeTokenSent else { return }
        guard let token = RemotePairing.makeResumeToken() else { return }
        resumeTokenSent = true
        shared.setResumeToken(token)
        sendResumeToken(id: id)
    }

    /// `grace` is the time left in the share, for as long as the phone may keep trying to return.
    /// Repeated with the same token when the user changes the limit.
    private func sendResumeToken(id: ConnectionID) {
        guard let token = shared.currentResumeToken() else { return }
        let remaining = reconnectDeadline().timeIntervalSince(now()).rounded(.up)
        let grace = Int(min(max(remaining, Self.minimumGrace), RemotePairing.extendedLifetime))
        announcedEnd = shared.endsAt()
        send(RemoteScreen.message("resume", ["token": token, "grace": grace]), on: id)
    }

    private func sendAccess(id: ConnectionID) {
        send(RemoteScreen.message("access", ["input": !viewOnly]), on: id)
    }

    private func afterHello(_ id: ConnectionID) {
        guard websocketID == id else { return }
        if state == .live {
            lastReceivedAt = now()
            sendResumeTokenIfNeeded(id: id)
            sendPanesIfNeeded(id: id)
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

    /// Resolves an optional `pane` field on input/paste/history. A missing field targets the
    /// selected pane; a string for another pane drops the message silently; a non-string is
    /// malformed.
    private func resolvePane(_ object: [String: Any], id: ConnectionID) -> PaneState? {
        guard let selected = selectedPaneID, let pane = paneStates[selected] else { return nil }
        guard let raw = object["pane"] else { return pane }
        guard let paneID = raw as? String else {
            malformed(id)
            return nil
        }
        guard paneID == selected else { return nil }
        return pane
    }

    private func handleInput(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let target = resolvePane(object, id: id) else { return }
        guard let data = object["data"] as? String else {
            malformed(id)
            return
        }
        guard !data.isEmpty, data.utf8.count <= 4096 else {
            malformed(id)
            return
        }
        guard !viewOnly else { sendLockedNotice(id); return }
        guard takeInputRateSlot(id) else { return }
        sendInputResult(target.input(data, false), id: id)
    }

    private func handlePaste(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let target = resolvePane(object, id: id) else { return }
        guard let data = object["data"] as? String else {
            malformed(id)
            return
        }
        guard !data.isEmpty, data.utf8.count <= Self.maxPasteBytes, !data.utf8.contains(0) else {
            malformed(id)
            return
        }
        guard !viewOnly else { sendLockedNotice(id); return }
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
        sendInputResult(target.input(data, true), id: id)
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
        guard let target = resolvePane(object, id: id) else { return }
        let current = now()
        if let last = lastHistoryAt, current.timeIntervalSince(last) < Self.historyInterval {
            limitHistory(number, on: id)
            return
        }
        lastHistoryAt = current
        resetHistoryNotices()
        // A workspace reads history on its serial input queue. Recheck ownership
        // after suspension so a late reply cannot cross a switch, removal or reconnect.
        let generation = selectionGeneration
        target.readHistory { [weak self, weak target] text in
            guard let self, let target, self.selectionGeneration == generation,
                  self.state == .live, self.websocketID == id, self.helloReceived,
                  self.lastHistoryAt == current, self.selectedPaneID == target.id,
                  self.paneStates[target.id] === target, self.shared.authenticateStoredCookie() else { return }
            if let text {
                self.sendHistory("history", Self.boundedHistory(text), number, on: id, pane: target.id)
            } else {
                self.sendHistory("notice", "History is not available.", number, on: id)
            }
        }
    }

    private func sendHistory(_ type: String, _ text: String, _ number: Int?, on id: ConnectionID, pane: String? = nil) {
        var fields: [String: Any] = ["text": text]
        if let number { fields["historyId"] = number }
        if let pane { fields["pane"] = pane }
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

    /// One low-rate, independently decodable tile. Never change the foreground
    /// acknowledgment chain or encode all sixteen panes on each snapshot.
    private func handlePreview(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else { end(.expired); return }
        guard let paneID = object["pane"] as? String,
              let request = Self.jsonInt(object["request"]), request > 0,
              let known = Self.jsonInt(object["version"]), known >= 0 else { malformed(id); return }
        guard let pane = paneStates[paneID], paneID != selectedPaneID else { return }
        let current = now()
        guard !encodingPreview, lastPreviewAt.map({ current.timeIntervalSince($0) >= 0.25 }) ?? true else { return }
        lastPreviewAt = current
        let version = pane.screenVersion
        func report(_ status: String) {
            send(RemoteScreen.message("preview", ["request": request, "pane": paneID, "status": status]), on: id)
        }
        guard !pane.scrollbackPaused else { report("paused"); return }
        guard let screen = pane.screen else { report("waiting"); return }
        guard known != version else { report("same"); return }
        encodingPreview = true
        let job = Task.detached(priority: .utility) {
            RemoteScreen.preview(screen.snapshot, appearance: screen.appearance,
                                 pane: paneID, version: version, request: request)
        }
        Task { @MainActor [weak self, weak pane] in
            let data = await job.value
            guard let self else { return }
            self.encodingPreview = false
            guard let pane, self.paneStates[paneID] === pane, self.selectedPaneID != paneID,
                  self.state == .live, self.helloReceived, self.websocketID == id,
                  self.shared.authenticateStoredCookie() else { return }
            if pane.scrollbackPaused {
                self.send(RemoteScreen.message("preview", ["request": request, "pane": paneID, "status": "paused"]), on: id)
            } else {
                self.send(data, on: id)
            }
        }
    }

    private func handleSelect(_ object: [String: Any], id: ConnectionID) {
        guard state == .live, helloReceived else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let raw = object["pane"], let paneID = raw as? String else {
            malformed(id)
            return
        }
        if let rawRequest = object["request"] {
            guard let request = Self.jsonInt(rawRequest), request > 0 else {
                malformed(id)
                return
            }
            selectionRequest = request
        }
        guard paneStates[paneID] != nil else {
            malformed(id)
            sendPanesIfNeeded(id: id, force: true)
            repaintSelectedPane()
            return
        }
        let current = now()
        guard selectWindowHasRoom(current) else {
            if !selectNoticeSent {
                selectNoticeSent = true
                send(RemoteScreen.message("notice", ["text": "Switching panes too fast."]), on: id)
            }
            sendPanesIfNeeded(id: id, force: true)
            repaintSelectedPane()
            return
        }
        selectTimes.append(current)
        selectNoticeSent = false
        if paneID == selectedPaneID {
            sendPanesIfNeeded(id: id)
            handleResync(id)
        } else {
            switchSelectedPane(to: paneID)
        }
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

    private func selectWindowHasRoom(_ current: Date) -> Bool {
        let cutoff = current.addingTimeInterval(-1)
        if let keep = selectTimes.firstIndex(where: { cutoff < $0 }) {
            if keep > 0 { selectTimes.removeFirst(keep) }
        } else {
            selectTimes.removeAll()
        }
        return selectTimes.count < Self.maxSelectsPerSecond
    }

    private func sendLockedNotice(_ id: ConnectionID) {
        send(RemoteScreen.message("notice", ["text": Self.lockedText]), on: id)
    }

    private func sendInputResult(_ result: RemoteInputResult, id: ConnectionID) {
        switch result {
        case .sent:
            break
        case .agentControls:
            send(RemoteScreen.message("notice", ["text": "An agent controls this terminal. Input was not sent."]), on: id)
        case .pendingReview:
            send(RemoteScreen.message("notice", ["text": "Review the pending request on the Mac. Input was not sent."]), on: id)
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
        if let paneID = selectedPaneID, let pane = paneStates[paneID], pane.screenVersion > current.version {
            sendScreenIfPossible()
        }
    }

    private func handleResync(_ id: ConnectionID) {
        let current = now(), cutoff = current.addingTimeInterval(-1)
        if let keep = resyncTimes.firstIndex(where: { cutoff < $0 }) {
            if keep > 0 { resyncTimes.removeFirst(keep) }
        } else {
            resyncTimes.removeAll()
        }
        guard resyncTimes.count < 10 else {
            closeWithPolicyViolation(id, reason: "resync")
            return
        }
        resyncTimes.append(current)
        acked = nil
        inFlight = nil
        sendScreenIfPossible()
    }

    /// A missing ack resends the latest screen as a full frame instead of ending the share.
    private func resendLatestScreenFull() {
        guard state == .live, helloReceived, let paneID = selectedPaneID,
              paneStates[paneID]?.screen != nil else { return }
        acked = nil
        inFlight = nil
        sendScreenIfPossible()
    }

    /// After a rejected select the phone discards its buffer and snaps back to the active pane, so
    /// always send a full frame of that pane even when its rows match the last acked frame.
    private func repaintSelectedPane() {
        acked = nil
        inFlight = nil
        unackedSince = nil
        sendScreenIfPossible()
    }

    private func sendScreenIfPossible() {
        guard state == .live else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let paneID = selectedPaneID, let pane = paneStates[paneID] else { return }
        guard !pane.scrollbackPaused else {
            if !pane.scrollbackPauseNoticeSent, helloReceived, let id = websocketID {
                pane.scrollbackPauseNoticeSent = true
                send(RemoteScreen.message("notice", ["text": Self.scrollbackPauseText]), on: id)
            }
            return
        }
        guard helloReceived, inFlight == nil, let id = websocketID, let screen = pane.screen else { return }
        let rows = RemoteScreen.encodedRows(screen.snapshot, appearance: screen.appearance)
        if let acked, RemoteScreen.isUnchanged(rows, from: acked.rows) { return }
        let seq = nextSeq
        let data: Data
        if let acked {
            data = RemoteScreen.frame(rows, seq: seq, base: acked.rows, baseSeq: acked.seq, pane: paneID)
        } else {
            data = RemoteScreen.frame(rows, seq: seq, base: nil, baseSeq: 0, pane: paneID)
        }
        nextSeq += 1
        let sentAt = now()
        inFlight = (seq, pane.screenVersion, sentAt, rows)
        if unackedSince == nil { unackedSince = sentAt }
        send(data, on: id)
    }

    private func switchSelectedPane(to paneID: String) {
        guard let pane = paneStates[paneID] else { return }
        selectionGeneration &+= 1
        selectedPaneID = paneID
        acked = nil
        inFlight = nil
        unackedSince = nil
        pane.scrollbackPauseNoticeSent = false
        guard state == .live, helloReceived, let id = websocketID else { return }
        sendPanesIfNeeded(id: id)
        sendScreenIfPossible()
    }

    private static func metadata(for snapshot: Snapshot) -> PaneState.Metadata {
        PaneState.Metadata(
            title: truncatedTitle(snapshot.title),
            agent: snapshot.control?.agent == true,
            exited: snapshot.exited
        )
    }

    private static func metadata(for pane: PaneState) -> PaneState.Metadata {
        pane.latestMetadata
    }

    /// Same 1024-UTF-16-unit rule as `RemoteScreen.maxTitle`.
    private static func truncatedTitle(_ value: String) -> String {
        guard value.utf16.count > RemoteScreen.maxTitle else { return value }
        var result = ""
        var units = 0
        for character in value {
            let count = String(character).utf16.count
            if units + count > RemoteScreen.maxTitle { break }
            result.append(character)
            units += count
        }
        return result
    }

    private func currentPanesMessage() -> PanesMessage? {
        guard let active = selectedPaneID else { return nil }
        var items: [PanesMessage.Item] = []
        for id in paneOrder {
            guard let pane = paneStates[id] else { continue }
            let meta = Self.metadata(for: pane)
            // Expose only the transport kind. Host and workspace labels stay in the Mac panel.
            let label = meta.title.isEmpty ? "Terminal \(id)" : meta.title
            let title = pane.isSSH ? Self.truncatedTitle("SSH · " + label) : meta.title
            items.append(PanesMessage.Item(id: id, title: title, agent: meta.agent, exited: meta.exited))
        }
        guard !items.isEmpty else { return nil }
        return PanesMessage(active: active, items: items, request: selectionRequest)
    }

    private func sendPanesIfNeeded(id: ConnectionID, force: Bool = false) {
        guard state == .live, helloReceived, websocketID == id else { return }
        guard shared.authenticateStoredCookie() else {
            end(.expired)
            return
        }
        guard let message = currentPanesMessage(), force || message != lastPanesMessage else { return }
        lastPanesMessage = message
        for id in paneOrder {
            guard let pane = paneStates[id] else { continue }
            pane.reported = Self.metadata(for: pane)
        }
        let items: [[String: Any]] = message.items.map {
            ["id": $0.id, "title": $0.title, "agent": $0.agent, "exited": $0.exited]
        }
        var fields: [String: Any] = ["active": message.active, "items": items, "previews": true, "requests": true]
        if let request = message.request { fields["request"] = request }
        send(RemoteScreen.message("panes", fields), on: id)
    }

    private func malformed(_ id: ConnectionID) {
        malformedCount += 1
        if malformedCount >= 20 {
            closeWithPolicyViolation(id, reason: "malformed")
        }
    }

    private func send(_ message: Data, on id: ConnectionID) {
        guard let sealed = channels[id]?.seal(message) else { return }
        server.send(sealed, as: .binary, on: id)
    }

    private func webSocketOpened(_ id: ConnectionID, role: SharedState.ConnectionRole) {
        guard !finished else {
            shared.clearWebSocket(id)
            server.close(id, code: 1000, reason: "")
            return
        }
        switch role {
        case .owner:
            websocketID = id
            helloReceived = false
            lastReceivedAt = now()
            malformedCount = 0
            resyncTimes.removeAll()
            selectionRequest = nil
            pasteTimes.removeAll()
            pasteNoticeSent = false
            lastHistoryAt = nil
            resetHistoryNotices()
            selectTimes.removeAll()
            selectNoticeSent = false
            lastPanesMessage = nil
            for pane in paneStates.values { pane.reported = nil }
            acked = nil
            inFlight = nil
            unackedSince = nil
            startHelloDeadline(id)
        case .candidate:
            guard candidateID == nil else {
                shared.clearWebSocket(id)
                server.close(id, code: 1008, reason: "hello required")
                return
            }
            candidateID = id
            startHelloDeadline(id)
        case .rejected:
            shared.clearWebSocket(id)
            server.close(id, code: 1000, reason: "")
        }
    }

    private func webSocketClosed(_ id: ConnectionID) {
        let wasViolation = violationIDs.remove(id) != nil
        channels.removeValue(forKey: id)
        if candidateID == id {
            candidateID = nil
            shared.clearWebSocket(id)
            cancelHelloTask(id)
            return
        }
        guard !finished, websocketID == id else { return }
        let wasHello = helloReceived
        websocketID = nil
        helloReceived = false
        lastReceivedAt = nil
        shared.clearWebSocket(id)
        cancelHelloTask(id)
        acked = nil
        inFlight = nil
        unackedSince = nil
        if wasViolation, state == .live {
            end(.closed)
            return
        }
        switch state {
        case .live:
            if wasHello {
                enterReconnecting()
            } else {
                end(.closed)
            }
        case .reconnecting:
            // A failed reconnect attempt keeps the existing grace deadline.
            break
        default:
            end(.closed)
        }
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
              shared.canOpenWebSocket() else { return false }
        return true
    }

    nonisolated func didOpenWebSocket(id: ConnectionID) {
        let role = shared.attachWebSocket(id)
        remoteOnMain { [weak self] in self?.webSocketOpened(id, role: role) }
    }

    nonisolated func didReceiveText(id: ConnectionID, _ text: String) {
        remoteOnMain { [weak self] in self?.receiveKey(text, on: id) }
    }

    nonisolated func didReceiveBinary(id: ConnectionID, _ data: Data) {
        remoteOnMain { [weak self] in self?.receiveSealed(data, on: id) }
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
        if !shared.canOpenWebSocket() {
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
