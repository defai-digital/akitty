import AppKit
import AgentIPC

/// Same-user processes may request. A human sheet or explicit client enrollment supplies host authority.
@MainActor final class AgentRequests {
    private let source: () -> [TerminalView]
    // Only the native approval UI can see SSH panes. Local IPC keeps its own filtered source.
    private let reviewPanes: () -> [TerminalView]
    let store: AgentEventStore
    let archive: RequestArchive
    private let savedApprovals: SavedAgentApprovals
    private let trustedAgents = TrustedAgents()
    var trustedClients: [TrustedAgents.Client] { trustedAgents.clients }
    private var lastTrustedDispatch: [UInt64: String] = [:]
    private let server: LocalRequestServer
    private let instance = UUID().uuidString
    private var timer: Timer?
    private var sessions: [UInt64: String] = [:]
    private var cursors: [UInt64: UInt64] = [:]
    private var workspaceAuditReads: Set<UInt64> = []
    /// Program-status state counts last recorded per pane. Only a change in counts is recorded: progress and message
    /// updates arrive at 2 Hz from a busy program and would otherwise rotate host records out of retention.
    private var reports: [UInt64: [String: Int]] = [:]
    /// A visible approval sheet. Each window shows at most one; each pane presents only its queue head.
    private struct Presented {
        weak var window: NSWindow?
        weak var sheet: NSWindow?
        weak var terminal: TerminalView? = nil
        let local: Bool
        let shownAt = ProcessInfo.processInfo.systemUptime
    }
    private var presented: [String: Presented] = [:]
    /// Windows reserved by a request between leaving the queue and attaching its sheet.
    private var reservedWindows: Set<ObjectIdentifier> = []
    /// Per-window time before which the next sheet may not appear: a click meant for one sheet must not land on the next.
    private var windowReadyTime: [ObjectIdentifier: TimeInterval] = [:]
    /// FIFO request IDs per pane session. Only the head can be presented or approved.
    private var queues: [UInt64: [String]] = [:] {
        didSet {
            let oldCount = humanApprovalCount(in: oldValue)
            if pendingApprovalCount != oldCount { onPendingChange?(pendingApprovalCount) }
        }
    }
    /// All queued requests, including clients that will bypass the sheet.
    var pendingCount: Int { queues.values.reduce(0) { $0 + $1.count } + (openingPaneID == nil ? 0 : 1) }
    var pendingApprovalCount: Int { humanApprovalCount(in: queues) }
    private func humanApprovalCount(in queues: [UInt64: [String]]) -> Int {
        queues.values.reduce(openingPaneID == nil ? 0 : 1) { count, queue in
            count + queue.count(where: { records[$0]?.client == nil })
        }
    }
    /// Called on the main actor when the number awaiting human review changes; the Dock badge follows it.
    var onPendingChange: (@MainActor (Int) -> Void)?
    var onOverviewChange: (() -> Void)?
    /// AppKit entry points. Only the explicit native approval path may call the pane factory.
    var paneApprovalWindow: (() -> NSWindow?)?
    var openDefaultPane: (() throws -> TerminalView)?
    var revealApprovalPane: ((TerminalView) -> Void)?
    private var openingPaneID: String? {
        didSet { if (openingPaneID == nil) != (oldValue == nil) { onPendingChange?(pendingApprovalCount) } }
    }
    private var records: [String: RequestRecord] = [:]
    private var finishedOrder: [String] = []
    /// Every caller-chosen ID seen this launch, kept after its status record is evicted so an ID never dispatches twice.
    private var seenRequestIDs: Set<String> = []
    static let seenRequestIDLimit = 4096
    /// Requests between enqueue and the end of their unwinding, including audit writes after leaving the queue.
    private var inFlight = 0
    /// Whether any request is queued, presented, or still unwinding.
    var hasActiveRequest: Bool { inFlight > 0 }
    private var stopped = false
    private var timeline: NSWindowController?
    var cooldownInterval: TimeInterval = 3
    /// Total lifetime of a request from enqueue; the sheet receives the remainder.
    var requestTimeout: TimeInterval = 120
    /// A queued request whose remaining time is shorter than this expires instead of flashing a sheet.
    var minimumReviewTime: TimeInterval = 10
    static let perPaneLimit = 8
    static let appLimit = 64
    static let finishedHistoryLimit = 256
    /// Host uptime and the local daemon's clock can advance differently over
    /// sleep. Compare their remaining durations, never their absolute timestamps.
    struct ReviewDeadline {
        let uptime: TimeInterval
        let workspace: WorkspaceApproval.Scope?

        func remaining(at now: TimeInterval, monotonicNow: UInt64? = nil) -> TimeInterval {
            let host = max(0, uptime - now)
            guard let workspace else { return host }
            let ticks = monotonicNow ?? clock_gettime_nsec_np(CLOCK_MONOTONIC)
            guard ticks < workspace.deadline else { return 0 }
            return min(host, TimeInterval(workspace.deadline - ticks) / 1_000_000_000)
        }
    }

    struct RequestRecord {
        enum LocalQueue { case waiting, cancelling }
        let id: String
        let generation = UUID()
        let received = Date()
        var historyKey: AgentRequestHistoryRow.Key { .init(id: id, generation: generation) }
        let pane: String
        let paneSession: UInt64
        let enqueued: TimeInterval
        let deadline: TimeInterval
        let workspaceName: String?
        var state: String
        var client: TrustedAgents.Client?
        var approval: String?
        var approvalDecision: String?
        var errorCode: String?
        var errorMessage: String?
        /// A permission decision can pass command requests that wait only for the pane's lease.
        var decision = false
        var reportedAgent: String?
        // The public "queued" state also covers audit writes and lease preparation.
        // Only the waiting loop can acknowledge a cancellation before those begin.
        var localQueue: LocalQueue?
        var workspaceScope: WorkspaceApproval.Scope?
        var reviewDeadline: ReviewDeadline { .init(uptime: deadline, workspace: workspaceScope) }
        var workspaceInstance: String?
        var observedWorkspaceReceipt = false
        var sshReference: SSHReviewReference?
        var sshReceipt: String?

        var approvalFields: [String: Any] {
            var fields = client?.fields ?? [:]
            if let approval { fields["approval"] = approval }
            if let approvalDecision { fields["approval_decision"] = approvalDecision }
            return fields
        }
    }
    /// A request failure that carries its request ID back to the caller.
    struct RequestFailure: LocalizedError {
        let message: String
        let requestID: String?
        var code = "rejected"
        var approvalFields: [String: Any] = [:]
        var errorDescription: String? { message }
    }
    private(set) var enabled = false
    var onFailure: ((String) -> Void)?
    private(set) var failure: String? { didSet { if let failure { onFailure?(failure) } } }
    init(source: @escaping () -> [TerminalView], store: AgentEventStore? = nil, path: String = LocalSocket.defaultPath,
         approvalDefaults: UserDefaults = .standard) {
        self.source = { source().filter { $0.session.acceptsLocalAgentRequests } }
        reviewPanes = source
        let events = store ?? AgentEventStore()
        self.store = events; archive = RequestArchive(store: events); server = LocalRequestServer(path: path)
        savedApprovals = SavedAgentApprovals(defaults: approvalDefaults)
    }
    func enrollTrustedClient(name: String) throws -> (client: TrustedAgents.Client, token: String) {
        let enrollment = try trustedAgents.enroll(name: name)
        later("trusted_client_enrolled", session: "host", provenance: "host", fields: enrollment.client.fields)
        return enrollment
    }
    func revokeTrustedClient(_ id: UUID) {
        guard let client = trustedAgents.revoke(id) else { return }
        // The final trust check and core dispatch run in the same MainActor turn. After
        // that check has approved the attempt, leave its outcome to the dispatch path.
        for id in queues.values.flatMap({ $0 }) where records[id]?.client == client && records[id]?.approval == nil {
            let reason = Self.trustRevoked
            records[id]?.errorCode = reason.code
            records[id]?.errorMessage = reason.message
            dequeue(id, state: reason.state)
        }
        later("trusted_client_revoked", session: "host", provenance: "host", fields: client.fields)
    }
    func startRecording() {
        guard timer == nil else { return }
        archive.start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.collectAll()
            }
        }
        for terminal in source() { register(terminal) }
    }
    func register(_ terminal: TerminalView) {
        guard timer != nil, !terminal.isShutdown, terminal.session.acceptsLocalAgentRequests, sessions[terminal.session.id] == nil else { return }
        let id = terminal.session.id; sessions[id] = UUID().uuidString
        if let approval = terminal.session.workspaceApproval { cursors[id] = approval.initialAuditSequence }
        let previous = terminal.onWillShutdown
        terminal.onWillShutdown = { [weak self, weak terminal] in
            defer { previous?() }
            guard let self, let terminal else { return }
            if terminal.session.workspaceApproval != nil {
                self.persist(event: "workspace_detached", id: id)
                for request in self.queues[id] ?? [] { self.endSheet(request) }
            } else { self.record(terminal, drain: true) }
            self.persist(event: "session_closed", id: id)
            self.cursors.removeValue(forKey: id); self.reports.removeValue(forKey: id); self.sessions.removeValue(forKey: id)
            self.agentSessions.removeValue(forKey: id); self.resumeOffers.removeValue(forKey: id)
            self.reportOrders.removeValue(forKey: id); self.agentSessionReporters.removeValue(forKey: id)
            self.agentReportEpochs.removeValue(forKey: id); self.reporterEpochCounter.removeValue(forKey: id)
            self.issuedReporterEpochs.removeValue(forKey: id); self.activitySequences.removeValue(forKey: id)
            self.deferredActivity.removeValue(forKey: id)
            self.lastTrustedDispatch.removeValue(forKey: id)
        }
        var fields: [String: Any] = [:]
        if let approval = terminal.session.workspaceApproval {
            fields = ["workspace_instance": approval.instance, "workspace_attachment": approval.attachment]
        }
        persist(event: "session_opened", id: id, fields: fields)
    }
    func setEnabled(_ value: Bool) throws {
        if value {
            guard !stopped else { throw AkittyError.core("Request service has stopped.") }
            startRecording()
            try server.start { [weak self] data, peer in
                guard let self else { return Data("{\"version\":1,\"ok\":false,\"error\":\"Host stopped\"}".utf8) }
                return await self.handle(data, peer: peer)
            }
            enabled = true
        } else {
            enabled = false; server.stop()
            cancelPendingApproval(localOnly: true)
            for terminal in source() where !terminal.isShutdown {
                if terminal.session.workspaceApproval != nil { terminal.reclaimAgentControl(nil) }
            }
        }
    }
    func stop() {
        stopped = true
        for terminal in reviewPanes() { terminal.sshReview?.stop() }
        cancelPendingApproval(); try? setEnabled(false); collectAll(drain: true); timer?.invalidate(); timer = nil
        archive.flush()
    }
    private func cancelPendingApproval(localOnly: Bool = false) {
        for (id, entry) in presented where !localOnly || entry.local { endSheet(id) }
    }
    private func endSheet(_ id: String) {
        guard let entry = presented[id], let sheet = entry.sheet, let window = entry.window, window.attachedSheet === sheet else { return }
        window.endSheet(sheet, returnCode: .abort)
    }
    /// Navigates to the oldest attached approval, optionally within a specific pane.
    @discardableResult func showPendingApproval(for pane: UInt64? = nil) -> Bool {
        guard let entry = presented.values.sorted(by: { $0.shownAt < $1.shownAt }).first(where: {
            (pane == nil || $0.terminal?.session.id == pane) && $0.sheet != nil && $0.window?.attachedSheet === $0.sheet
        }) else { return false }
        return reveal(entry)
    }
    private func reveal(_ entry: Presented) -> Bool {
        guard let window = entry.window, let sheet = entry.sheet, window.attachedSheet === sheet else { return false }
        if let terminal = entry.terminal { revealApprovalPane?(terminal) }
        guard window.attachedSheet === sheet else { return false }
        Self.raise(window)
        sheet.makeKeyAndOrderFront(nil)
        return true
    }
    private static func raise(_ window: NSWindow) {
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
    struct PendingSummary {
        let count: Int
        let oldestWait: TimeInterval
        var sheetSeconds: Int?
    }

    /// A permission prompt can pass a command blocked on input ownership. Only
    /// the attached sheet's request supplies the countdown, regardless of FIFO order.
    func pendingSummary(for sessionID: UInt64) -> PendingSummary? {
        guard let queue = queues[sessionID] else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        var count = 0, oldest: TimeInterval = 0
        var sheetSeconds: Int?
        for id in queue {
            guard let record = records[id], record.client == nil, record.approval == nil,
                  record.localQueue != .cancelling else { continue }
            let remaining = record.reviewDeadline.remaining(at: now)
            guard remaining > 0 else { continue }
            if record.state == "awaiting_approval" {
                guard attachedSheet(record, now: now) != nil else { continue }
                sheetSeconds = Int(ceil(remaining))
            } else if record.state != "queued" || remaining < minimumReviewTime { continue }
            count += 1
            oldest = max(oldest, now - record.enqueued)
        }
        return count == 0 ? nil : PendingSummary(count: count, oldestWait: oldest, sheetSeconds: sheetSeconds)
    }
    func trustedExecutionSummary(for sessionID: UInt64) -> String? {
        if let name = queues[sessionID]?.lazy.compactMap({ self.records[$0]?.client?.name }).first {
            return "Trusted request queued · \(name)"
        }
        return lastTrustedDispatch[sessionID].map { "Last auto-approved · \($0)" }
    }
    /// Current state of a request this launch received. Any same-user process can ask, so the reply carries no
    /// command text or fingerprint: a hash of a short command is easy to guess.
    func status(of requestID: String) -> [String: Any]? {
        guard let record = records[requestID], record.sshReference == nil else { return nil }
        var result: [String: Any] = ["request_id": record.id, "state": record.state, "pane": record.pane]
        if let position = queues[record.paneSession]?.firstIndex(of: record.id) { result["queue_position"] = position }
        result.merge(record.approvalFields) { _, new in new }
        if let code = record.errorCode { result["error_code"] = code }
        if let message = record.errorMessage { result["error"] = message }
        return result
    }
    nonisolated static func isValidRequestID(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._:-".unicodeScalars.contains($0) }
    }
    /// The leading characters of `text` whose JSON-escaped UTF-8 form fits `limit` bytes. JSON escaping
    /// only expands bytes (`"` and `\` double, control characters become sequences), so bounding the
    /// escaped form keeps a full 16-pane `list` page inside the local frame limit no matter what the
    /// panes report: OSC 7 directories and titles are untrusted terminal output.
    static func boundedField(_ text: String, escapedLimit: Int) -> String {
        var budget = 0, end = text.startIndex
        for character in text {
            let cost = character.unicodeScalars.reduce(0) { cost, scalar in
                cost + (scalar == "\"" || scalar == "\\" || scalar == "\n" || scalar == "\r" || scalar == "\t" ? 2 : scalar.value < 0x20 ? 6 : scalar.utf8.count)
            }
            if budget + cost > escapedLimit { break }
            budget += cost; end = text.index(after: end)
        }
        return String(text[..<end])
    }
    /// Leaves the pane's queue at once, so the next request does not wait behind this one's audit write.
    private func dequeue(_ id: String, state: String) {
        guard var record = records[id] else { return }
        record.state = state; records[id] = record
        if var queue = queues[record.paneSession], let index = queue.firstIndex(of: id) {
            queue.remove(at: index)
            queues[record.paneSession] = queue.isEmpty ? nil : queue
        }
    }
    private func finish(_ id: String, state: String) {
        dequeue(id, state: state)
        if let record = records[id] { archive.record(record) }
        finishedOrder.append(id)
        while finishedOrder.count > Self.finishedHistoryLimit { records.removeValue(forKey: finishedOrder.removeFirst()) }
    }
    private func persist(event: String, id: UInt64, provenance: String = "host", fields: [String: Any] = [:]) {
        later(event, session: sessions[id] ?? "unknown", provenance: provenance, fields: ["pane_session_id": id].merging(fields) { _, new in new })
    }
    /// Routine observations are written off the main thread; the store keeps them in order with synchronous appends.
    private func later(_ event: String, session: String, provenance: String, fields: [String: Any]) {
        store.appendLater(event: event, session: session, provenance: provenance, fields: fields) { [weak self] message in self?.failure = message }
    }
    private func collectAll(drain: Bool = false) {
        archive.expireDueSummaries()
        for terminal in source() where !terminal.isShutdown { register(terminal); record(terminal, drain: drain) }
    }
    /// The timer can skip `control_audit` only when the snapshot already shows no agent lease and no unseen sequence.
    /// Blocked keystrokes under a lease are audited without bumping that revision, so a leased pane is always read.
    /// A missing snapshot is not proof of idleness. `drain` is the shutdown, export, and approval path.
    nonisolated static func canSkipAuditRead(agent: Bool?, auditSeq: UInt64?, cursor: UInt64) -> Bool {
        guard agent == false, let auditSeq else { return false }
        return auditSeq <= cursor
    }
    private func record(_ terminal: TerminalView, drain: Bool = false) {
        let id = terminal.session.id, after = cursors[id] ?? 0
        // A disconnected workspace can remain on screen for inspection.
        // Its last report must not reopen an observation after session_closed.
        guard terminal.session.workspace == nil || sessions[id] != nil else { return }
        let control = terminal.snapshot?.control
        if drain || !Self.canSkipAuditRead(agent: control?.agent, auditSeq: control?.audit_seq, cursor: after) {
            if let approval = terminal.session.workspaceApproval {
                if approval.connected, workspaceAuditReads.insert(id).inserted {
                    Task {
                        defer { workspaceAuditReads.remove(id) }
                        do {
                            let data = try await approval.audit(after: after)
                            if sessions[id] != nil { try recordAudit(data, id: id, after: after) }
                        } catch {
                            // Losing one attachment must not disable approval on other panes.
                            if sessions[id] != nil { persist(event: "workspace_audit_unavailable", id: id) }
                            approval.disconnect()
                        }
                    }
                }
            } else {
                do { try recordAudit(terminal.session.controlAudit(after: after), id: id, after: after) }
                catch { failure = error.localizedDescription }
            }
        }
        if let status = terminal.snapshot?.program_status {
            let counts = Dictionary(grouping: status.records, by: \.state).mapValues(\.count)
            if reports[id] != counts {
                later("program_status_observed", session: sessions[id] ?? "unknown", provenance: "program_untrusted", fields: ["pane_session_id": id, "state_counts": counts])
                reports[id] = counts
            }
        }
    }
    private func recordAudit(_ data: Data, id: UInt64, after: UInt64) throws {
        let page = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let oldest = page?["oldest_seq"] as? UInt64, oldest > after + 1 {
            later("source_gap", session: sessions[id] ?? "unknown", provenance: "host", fields: ["after": after, "oldest_available": oldest])
        }
        for event in page?["events"] as? [[String: Any]] ?? [] {
            guard let sequence = event["seq"] as? UInt64, let name = event["event"] as? String else { continue }
            var fields: [String: Any] = ["pane_session_id": id, "core_sequence": sequence, "observed_time_ms": event["time_ms"] ?? NSNull()]
            if let command = event["command"] as? String { fields["command_sha256"] = AgentEventStore.digest(command); fields["command_bytes"] = command.utf8.count }
            if let actor = event["actor"] as? String { fields["host_actor_label"] = actor }
            later(name, session: sessions[id] ?? "unknown", provenance: name.contains("untrusted") ? "shell_untrusted" : "host", fields: fields)
            cursors[id] = sequence
        }
    }

    /// Snapshot values are hints for listing and queue pacing only. The daemon
    /// checks the live shell and lease before opening and consuming a review.
    private func observation(_ terminal: TerminalView) -> ShellState? {
        if terminal.session.workspace == nil { return try? terminal.session.shellState() }
        guard let approval = terminal.session.workspaceApproval, approval.connected, let snapshot = terminal.snapshot else { return nil }
        return ShellState(shell: snapshot.shell, control: snapshot.control, title: snapshot.title,
                          exited: snapshot.exited, program_status: snapshot.program_status,
                          tty_device: snapshot.exited ? nil : approval.device)
    }
    private func attachmentState(_ id: String, _ terminal: TerminalView) -> WorkspaceApproval.ScopeState {
        if let reference = records[id]?.sshReference {
            guard let permission = terminal.sshReview?.current,
                  permission.reference == reference, permission.valid else { return .invalidated }
            return .current
        }
        guard terminal.session.workspace != nil else { return .current }
        guard let approval = terminal.session.workspaceApproval, let scope = records[id]?.workspaceScope,
              terminal.snapshot?.exited != true else { return .invalidated }
        return approval.status(of: scope)
    }
    private func currentAttachment(_ id: String, _ terminal: TerminalView) -> Bool {
        attachmentState(id, terminal) == .current
    }
    private func checkAttachment(_ id: String, _ terminal: TerminalView) throws {
        switch attachmentState(id, terminal) {
        case .current: return
        case .expired: throw Self.expiredApproval
        case .invalidated: throw Self.cancelledApproval
        }
    }
    private func paneID(_ terminal: TerminalView) -> String { "\(instance)/\(terminal.session.id)" }
    enum Origin {
        case localProcess(LocalPeer), siri, ssh(SSHPermission)
        var remote: SSHPermission? {
            if case .ssh(let permission) = self { return permission }
            return nil
        }
        var actor: String {
            switch self {
            case .localProcess(let peer): return "local process \(peer.pid)"
            case .siri: return "Siri / Shortcuts"
            case .ssh: return "SSH permission hook"
            }
        }
        @MainActor func isValid(enabled: Bool) -> Bool {
            switch self {
            case .localProcess(let peer): return enabled && peer.connected
            case .siri: return true
            case .ssh(let permission): return permission.valid
            }
        }
        @MainActor var fields: [String: Any] {
            switch self {
            case .localProcess(let peer): return ["peer_uid": peer.uid, "peer_pid": peer.pid]
            case .siri: return ["request_source": "siri_shortcuts"]
            case .ssh(let permission):
                return ["request_source": "ssh_permission", "remote_pid_reported": permission.reportedPID,
                        "workspace_pane": permission.reference.pane]
            }
        }
        var explanation: String {
            switch self {
            case .localProcess(let peer): return "Connection opened by OS process \(peer.pid), user \(peer.uid). Agent/product identity and shell-reported directory are not verified. This command uses your shell's permissions. Reclaim returns input without stopping it."
            case .siri: return "Requested through Siri or Shortcuts. Review the exact command and target; speech recognition may differ from what you intended. The directory is reported by the shell and is not verified. This command uses your shell's permissions. Reclaim returns input without stopping it."
            case .ssh: return "The remote agent handles execution."
            }
        }
    }
    private func includes(_ terminal: TerminalView, for origin: Origin) -> Bool {
        if let permission = origin.remote {
            return terminal.sshReview?.current === permission && reviewPanes().contains { $0 === terminal }
        }
        return source().contains { $0 === terminal }
    }
    /// Ends a request before approval without dispatch. `state` is what `status` reports.
    private struct QueueEnd: LocalizedError {
        let message: String
        let state: String
        var errorCode: String? = nil
        var code: String { errorCode ?? state }
        var errorDescription: String? { message }
    }
    private static var trustRevoked: QueueEnd {
        QueueEnd(message: "Trust for this client was revoked. Nothing was dispatched.", state: "cancelled", errorCode: "trust_revoked")
    }
    private func checkTrust(_ client: TrustedAgents.Client) throws {
        guard trustedAgents.contains(client) else { throw Self.trustRevoked }
    }
    /// Waits until this request is its pane's oldest and its window can show a sheet. No lease is held while queued,
    /// so a waiting request never blocks human input. Returns the window that will carry the sheet.
    private func waitForTurn(id: String, terminal: TerminalView, origin: Origin, deadline: TimeInterval, requireUnleased: Bool, client: TrustedAgents.Client? = nil) async throws -> NSWindow {
        let limit = ReviewDeadline(uptime: deadline, workspace: records[id]?.workspaceScope)
        if limit.workspace != nil, case .localProcess = origin {
            records[id]?.localQueue = .waiting
        }
        defer { records[id]?.localQueue = nil }
        var round = 0
        while true {
            if records[id]?.localQueue == .cancelling {
                throw QueueEnd(message: "Cancelled in Request History before review. Nothing was dispatched.", state: "cancelled")
            }
            if let client { try checkTrust(client) }
            try Task.checkCancellation()
            let attachment = attachmentState(id, terminal)
            guard !stopped, origin.isValid(enabled: enabled), attachment != .invalidated else {
                throw QueueEnd(message: "The caller disconnected or Local Agent Requests stopped before approval. Nothing was dispatched.", state: "cancelled")
            }
            var head = queues[terminal.session.id]?.first == id
            // A command request held back only by the pane's lease (an approved command awaiting reclaim) must not
            // hold back the agent's own permission prompt behind it.
            if !head, !requireUnleased, records[id]?.decision == true, let queue = queues[terminal.session.id], let index = queue.firstIndex(of: id),
               queue[..<index].allSatisfy({ records[$0]?.decision == false && records[$0]?.state == "queued" }),
               observation(terminal)?.control?.agent == true { head = true }
            // Enumerating panes is the costly check; a request behind others repeats it about once a second.
            let checkSource = head || round % 10 == 0
            round += 1
            guard !terminal.isShutdown, !checkSource || includes(terminal, for: origin) else {
                throw QueueEnd(message: "Request source or target terminal is no longer available. Nothing was dispatched.", state: "cancelled")
            }
            let now = ProcessInfo.processInfo.systemUptime
            // A delayed poll can miss the entire review margin. Only an intact
            // attachment can expire here. Loss of the caller or pane cancels first.
            let remaining = limit.remaining(at: now)
            guard attachment == .current, remaining > 0, client != nil || remaining >= minimumReviewTime else {
                throw QueueEnd(message: "Approval request expired while queued. Nothing was dispatched; do not automatically retry.", state: "expired")
            }
            if head, let window = terminal.window {
                let key = ObjectIdentifier(window)
                // While another approval is on screen, a new sheet attaches quietly and needs a window the human can see.
                // An approved command keeps its pane leased until the human reclaims it. The next request waits for
                // that instead of failing to acquire control; it still expires on its own schedule.
                if !reservedWindows.contains(key), window.attachedSheet == nil, now >= windowReadyTime[key] ?? 0,
                   presented.isEmpty || (window.isVisible && !window.isMiniaturized),
                   !requireUnleased || observation(terminal).map({ $0.control?.agent != true }) == true { return window }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    /// Checks a request's ID and limits, then queues it for its pane. The caller must balance it with `release`.
    private func admit(requestID: String?, terminal: TerminalView, origin: Origin, client: TrustedAgents.Client? = nil) throws -> (id: String, deadline: TimeInterval) {
        if let permission = origin.remote {
            guard client == nil, requestID == nil, terminal.session.workspace?.host != nil,
                  terminal.sshReview?.current === permission else { throw Self.cancelledApproval }
        } else if terminal.session.workspace != nil {
            guard case .localProcess = origin, terminal.session.acceptsLocalAgentRequests else {
                throw AkittyError.core("Only local agent requests can ask for workspace approval.")
            }
            guard client == nil else {
                throw RequestFailure(message: "Trusted tokens cannot authorize a workspace. Use a client without AKITTY_AGENT_TOKEN for individual review.",
                                     requestID: requestID, code: "workspace_requires_human")
            }
        }
        if let requestID {
            guard Self.isValidRequestID(requestID) else {
                throw RequestFailure(message: "Invalid request_id. Use 1 to 64 letters, digits, '.', '_', ':' or '-'.", requestID: nil)
            }
            // Assigned IDs are in `records` too: a caller must not take over one AkiTTY handed out.
            if seenRequestIDs.contains(requestID) || records[requestID] != nil {
                let state = records[requestID].map { " (state: \($0.state))" } ?? ""
                throw RequestFailure(message: "Request \(requestID) was already received in this launch\(state). It was not queued or dispatched again; use status to check it.", requestID: requestID, code: "duplicate_request")
            }
            guard seenRequestIDs.count < Self.seenRequestIDLimit else {
                throw RequestFailure(message: "This launch has recorded \(Self.seenRequestIDLimit) caller-chosen request IDs. Omit request_id to let AkiTTY assign one.", requestID: requestID)
            }
        }
        // NSTabView takes an unselected tab out of the view hierarchy.
        // The host's pane list still owns its live local review attachment.
        // waitForTurn requires a mounted window before acquiring any lease.
        let canQueueOffscreen = terminal.session.workspaceApproval?.connected == true && origin.remote == nil
        guard !stopped, origin.isValid(enabled: enabled), !terminal.isShutdown,
              includes(terminal, for: origin), terminal.window != nil || canQueueOffscreen else {
            throw AkittyError.core("Request source or target terminal is no longer available.")
        }
        guard failure == nil else { throw AkittyError.core("Event recording failed; restart AkiTTY after restoring event storage.") }
        let pane = terminal.session.id
        guard (queues[pane]?.count ?? 0) < Self.perPaneLimit else {
            throw RequestFailure(message: "This pane already has \(Self.perPaneLimit) queued requests. Request not queued; do not automatically retry.", requestID: requestID, code: "busy", approvalFields: client?.fields ?? [:])
        }
        guard pendingCount < Self.appLimit else {
            throw RequestFailure(message: "AkiTTY already has \(Self.appLimit) queued requests. Request not queued; do not automatically retry.", requestID: requestID, code: "busy", approvalFields: client?.fields ?? [:])
        }
        let id = requestID ?? UUID().uuidString
        let enqueued = ProcessInfo.processInfo.systemUptime
        if let client {
            try checkTrust(client)
            guard queues.values.joined().count(where: { records[$0]?.client == client }) < TrustedAgents.pendingLimit else {
                throw RequestFailure(message: "This trusted client already has \(TrustedAgents.pendingLimit) queued requests. Request not queued; do not automatically retry.", requestID: requestID, code: "busy", approvalFields: client.fields)
            }
            guard trustedAgents.consumeRequest(for: client, now: enqueued) else {
                throw RequestFailure(message: "This trusted client has reached its limit of \(TrustedAgents.requestLimit) requests per minute. Request not queued; do not automatically retry.", requestID: requestID, code: "rate_limited", approvalFields: client.fields)
            }
        }
        if requestID != nil { seenRequestIDs.insert(id) }
        let deadline = min(enqueued + requestTimeout, origin.remote?.deadline ?? .infinity)
        records[id] = RequestRecord(id: id, pane: paneID(terminal), paneSession: pane, enqueued: enqueued,
                                    deadline: deadline, workspaceName: terminal.session.workspaceLabel,
                                    state: "queued", client: client)
        records[id]?.sshReference = origin.remote?.reference
        if let approval = terminal.session.workspaceApproval {
            records[id]?.workspaceScope = approval.scope(timeout: requestTimeout)
            records[id]?.workspaceInstance = approval.instance
        }
        queues[pane, default: []].append(id)
        inFlight += 1
        return (id, deadline)
    }
    /// Ends a request's slot: frees its window (arming the cooldown only after a sheet the human saw) and records its state.
    private func release(_ id: String, reserved: ObjectIdentifier?, prompted: Bool, outcome: String) {
        if let reserved {
            reservedWindows.remove(reserved)
            if prompted { coolDown(window: reserved) }
        }
        presented.removeValue(forKey: id)
        finish(id, state: outcome)
        inFlight -= 1
    }
    private func coolDown(window: ObjectIdentifier) {
        let now = ProcessInfo.processInfo.systemUptime
        windowReadyTime = windowReadyTime.filter { $0.value > now }
        windowReadyTime[window] = now + cooldownInterval
    }
    /// Shows one approval sheet for the request at its pane's head. Throws, rather than returning a denial, when
    /// no sheet could be shown. A dismissal or expiry never becomes a human answer.
    private func showSheet(_ alert: NSAlert, id: String, window: NSWindow, terminal: TerminalView, origin: Origin,
                           deadline: TimeInterval, onShown: () -> Void) async throws -> Answer {
        if Task.isCancelled { throw CancellationError() }
        guard !stopped, origin.isValid(enabled: enabled), !terminal.isShutdown,
              terminal.window === window, window.attachedSheet == nil else {
            throw Self.cancelledApproval
        }
        try checkAttachment(id, terminal)
        let limit = ReviewDeadline(uptime: deadline, workspace: records[id]?.workspaceScope)
        guard limit.remaining(at: ProcessInfo.processInfo.systemUptime) >= minimumReviewTime else {
            throw Self.expiredApproval
        }
        // Only the first visible approval takes focus; later ones attach quietly and wait for the human.
        // Decided here, from live state, so two windows reaching this point together cannot both activate.
        let quiet = presented.keys.contains(where: { $0 != id })
        // A quiet sheet does not bring its window forward, so the window must still be on screen now.
        if quiet, !window.isVisible || window.isMiniaturized {
            throw AkittyError.core("The approval could not be shown because its window was hidden. Nothing was dispatched; do not automatically retry.")
        }
        if quiet { NSApp.requestUserAttention(.informationalRequest) }
        else {
            revealApprovalPane?(terminal)
            Self.raise(window)
        }
        let local: Bool
        if case .localProcess = origin { local = true } else { local = false }
        presented[id] = Presented(window: window, sheet: alert.window, terminal: terminal, local: local)
        onShown()
        onOverviewChange?()
        let answer = await Self.answer(alert, in: window, deadline: limit, raisesSheet: !quiet, showsCountdown: true, valid: { [weak self, weak terminal] in
            guard let self, let terminal, !self.stopped, origin.isValid(enabled: self.enabled),
                  !terminal.isShutdown, terminal.window === window, window.isVisible else { return false }
            return self.currentAttachment(id, terminal)
        })
        // The sheet ended from a hidden window or cancelled intent; never let that read as approval.
        if Task.isCancelled { throw CancellationError() }
        if answer == .expired { throw Self.expiredApproval }
        if answer == .unanswered { throw Self.cancelledApproval }
        if answer.allows {
            guard !stopped, origin.isValid(enabled: enabled), !terminal.isShutdown, terminal.window === window else {
                throw Self.cancelledApproval
            }
            try checkAttachment(id, terminal)
        }
        if quiet, answer.allows { revealApprovalPane?(terminal) }
        return answer
    }
    private static var expiredApproval: QueueEnd {
        QueueEnd(message: "Approval expired without an answer. Nothing was dispatched.", state: "expired")
    }
    private static var cancelledApproval: QueueEnd {
        QueueEnd(message: "Approval was cancelled before an answer. The service, caller, pane, or window may no longer be available. Nothing was dispatched.", state: "cancelled")
    }
    private func markApproval(_ id: String, by method: String, allowed: Bool) {
        records[id]?.approval = method
        records[id]?.approvalDecision = allowed ? "allowed" : "denied"
    }
    /// Records how a request ended and converts the error for its caller.
    private func conclude(_ error: Error, id: String, eventSession: String, outcome: inout String) async -> Error {
        collectAll(drain: true)
        let reason: Error = error is WorkspaceApproval.Expired ? Self.expiredApproval : error
        let error: Error = records[id]?.errorCode == "trust_revoked" ? Self.trustRevoked : reason
        let fields = (records[id]?.approvalFields ?? [:]).merging(["request_id": id]) { _, new in new }
        let event: String?
        if let end = error as? QueueEnd {
            outcome = end.state
            event = end.state == "expired" ? "request_expired" : "request_cancelled"
        } else if error is CancellationError {
            outcome = "cancelled"
            event = "request_cancelled"
        } else if error is AgentCommandHost.DispatchUnknown {
            outcome = "outcome_unknown"
            event = "dispatch_outcome_unknown"
        } else {
            if error is AgentCommandHost.Denied { outcome = "denied" }
            else if outcome != "outcome_unknown" { outcome = "failed" }
            event = records[id]?.client == nil ? nil : "trusted_request_failed"
        }
        let code = (error as? QueueEnd)?.code ?? (error is AgentCommandHost.ShellNotReady ? "shell_not_ready" : outcome)
        let message = error is CancellationError ? "Request was cancelled before completion." : error.localizedDescription
        records[id]?.errorCode = code
        records[id]?.errorMessage = message
        if let event {
            dequeue(id, state: outcome)
            do { try await store.appendDurably(event: event, session: eventSession, provenance: "host", fields: fields.merging(["error_code": code]) { _, new in new }) }
            catch { failure = error.localizedDescription }
        }
        // Preserve native Swift cancellation. The socket handler translates that into an error response.
        if error is CancellationError { return error }
        return RequestFailure(message: message, requestID: id, code: code, approvalFields: records[id]?.approvalFields ?? [:])
    }
    /// System intents and socket requests share approval and audit handling.
    /// Siri does not enable the local socket or carry core authorizations.
    /// Requests for different panes queue independently. Each pane presents only its oldest request, and
    /// a request's lifetime (120 s by default) counts from enqueue; waiting never extends it.
    /// Where a local request came from: the pane whose program asked (found from the caller's terminal, never
    /// from what it sends), or nil for a caller outside every pane. The request still queues on its target pane.
    enum Source: Equatable {
        case notLocal
        case outsidePanes
        case pane(UInt64)
    }
    /// The line the approval sheet shows about the source, relative to the target pane.
    static func describe(_ source: Source, target: UInt64) -> String? {
        switch source {
        case .notLocal: return nil
        case .outsidePanes: return "Requested by a program outside every AkiTTY pane."
        case .pane(let id):
            // The pane is where the requesting program (or the agent that started it) runs. Program-set titles are
            // left out: any program can set one, and quoting it would let a title masquerade as AkiTTY's text.
            if id == target { return "Requested by a program started in this pane. The command runs here, in Terminal \(target)." }
            return "Requested by a program started in another pane, Terminal \(id). The command runs in Terminal \(target), not in the requesting pane."
        }
    }
    static func sourceFields(_ source: Source) -> [String: Any] {
        switch source {
        case .notLocal: return [:]
        case .outsidePanes: return ["source": "outside_panes"]
        case .pane(let id): return ["source_pane_session_id": id]
        }
    }
    func source(for peer: LocalPeer) -> Source {
        guard let pane = pane(for: peer) else { return .outsidePanes }
        return .pane(pane.session.id)
    }
    func request(_ command: String, in terminal: TerminalView, origin: Origin, requestID: String? = nil, source: Source = .notLocal) async throws -> [String: Any] {
        try await request(command, in: terminal, origin: origin, requestID: requestID, source: source, client: nil)
    }
    private func request(_ command: String, in terminal: TerminalView, origin: Origin, requestID: String?, source: Source, client: TrustedAgents.Client?) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard origin.remote == nil else { throw AkittyError.core("SSH permission hooks cannot request terminal input.") }
        try AgentCommandHost.validateCommand(command)
        let (id, deadline) = try admit(requestID: requestID, terminal: terminal, origin: origin, client: client)
        // The cooldown only follows a sheet the human actually saw: a request that failed before display
        // (a busy shell) must not delay the immediate retry.
        var prompted = false
        var reserved: ObjectIdentifier?
        var outcome = "failed"
        defer { release(id, reserved: reserved, prompted: prompted, outcome: outcome) }
        startRecording(); register(terminal)
        let eventSession = sessions[terminal.session.id] ?? "unknown"
        do {
            return try await withTaskCancellationHandler {
                let window = try await waitForTurn(id: id, terminal: terminal, origin: origin, deadline: deadline, requireUnleased: true, client: client)
                let key = ObjectIdentifier(window); reserved = key; reservedWindows.insert(key)
                // Persist intent before acquiring authority; an I/O failure prevents dispatch.
                try await store.appendDurably(event: "execution_requested", session: eventSession, provenance: "host",
                    fields: origin.fields.merging(["pane_session_id": terminal.session.id, "request_id": id, "command_sha256": AgentEventStore.digest(command), "command_bytes": command.utf8.count]) { _, value in value }
                        .merging(Self.sourceFields(source)) { _, value in value }
                        .merging(client.map { $0.fields.merging(["approval_policy": "trusted"]) { _, new in new } } ?? [:]) { _, value in value })
                if let client { try checkTrust(client) }
                try Task.checkCancellation()
                guard !stopped, origin.isValid(enabled: enabled) else { throw AkittyError.core("Request service or caller has stopped.") }
                let dispatch: AgentDispatch
                if let approval = terminal.session.workspaceApproval {
                    dispatch = try await workspaceCommand(approval, command: command, id: id, terminal: terminal, window: window,
                                                          origin: origin, from: source, deadline: deadline, eventSession: eventSession,
                                                          onShown: { prompted = true })
                } else {
                    let host = AgentCommandHost(session: terminal.session)
                    let receipt = try await host.execute(actor: client?.leaseOwner ?? origin.actor, command: command, beforeAuthorization: {
                        guard let client else { return }
                        // MainActor runs this check and the core authorization/dispatch without suspension.
                        try checkTrust(client)
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw Self.expiredApproval }
                        guard !stopped, origin.isValid(enabled: enabled), !terminal.isShutdown,
                              terminal.window === window, self.source().contains(where: { $0 === terminal }) else { throw Self.cancelledApproval }
                        guard failure == nil else { throw AkittyError.core("Event recording failed; restart AkiTTY after restoring event storage.") }
                        markApproval(id, by: "trusted", allowed: true)
                    }) { [weak self] request in
                        // A cancelled intent or an unshown sheet is not a human denial: throwing releases the lease instead.
                        guard let self else { throw CancellationError() }
                        if client != nil { return true }
                        let from = Self.describe(source, target: terminal.session.id)
                        let alert = AgentCommandHost.approvalAlert(request, callerDescription: from.map { $0 + "\n" + origin.explanation } ?? origin.explanation)
                        // Anything but an explicit allow fails closed for a command: nothing is typed.
                        let answer = try await self.showSheet(alert, id: id, window: window, terminal: terminal, origin: origin, deadline: deadline) {
                            prompted = true
                            self.records[id]?.state = "awaiting_approval"
                        }
                        self.markApproval(id, by: "human", allowed: answer == .allow)
                        return answer == .allow
                    }
                    dispatch = receipt.dispatch
                }
                outcome = "dispatched"
                if let client {
                    lastTrustedDispatch[terminal.session.id] = client.name
                    persist(event: "execution_auto_approved", id: terminal.session.id, fields:
                        (records[id]?.approvalFields ?? [:]).merging(["request_id": id]) { _, new in new })
                }
                record(terminal, drain: true)
                guard failure == nil else {
                    outcome = "outcome_unknown"
                    throw AkittyError.core("Command was dispatched, but event recording failed. Outcome is uncertain; do not retry automatically.")
                }
                let fields: [String: Any] = ["accepted": dispatch.accepted, "after_command_id": dispatch.after_command_id, "event_session": eventSession,
                    "request_id": id, "completion_untrusted": true, "input_remains_leased": true,
                    "next_step": "Review the terminal, then click Reclaim Input. The process keeps running."]
                return fields.merging(records[id]?.approvalFields ?? [:]) { _, new in new }
            } onCancel: {
                Task { @MainActor [weak self] in self?.endSheet(id) }
            }
        } catch {
            throw await conclude(error, id: id, eventSession: eventSession, outcome: &outcome)
        }
    }

    /// Keep the existing queue, deadline, review sheet and event writer. Only
    /// the daemon holds the pending command and can consume its one-shot lease.
    private func workspaceCommand(_ approval: WorkspaceApproval, command: String, id: String, terminal: TerminalView,
                                  window: NSWindow, origin: Origin, from: Source, deadline: TimeInterval,
                                  eventSession: String, onShown: () -> Void) async throws -> AgentDispatch {
        guard case .localProcess(let peer) = origin, let target = terminal.session.workspace, target.host == nil,
              let scope = records[id]?.workspaceScope else { throw Self.cancelledApproval }
        func check() throws {
            try Task.checkCancellation()
            guard !stopped, enabled, peer.connected, failure == nil, !terminal.isShutdown,
                  terminal.window === window, source().contains(where: { $0 === terminal }) else { throw Self.cancelledApproval }
            try checkAttachment(id, terminal)
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Self.expiredApproval }
        }
        try check()
        let ticket = try await approval.begin(id: id, command: command, peer: peer, scope: scope)
        terminal.poll()
        var decided = false
        do {
            try check()
            guard ticket.directory.utf8.count <= 1024,
                  !ticket.directory.unicodeScalars.contains(where: AgentCommandHost.invalidLineScalar) else {
                throw AkittyError.core("The workspace shell directory cannot be displayed safely.")
            }
            let request = AgentCommandRequest(sessionID: terminal.session.id, actor: origin.actor, command: command,
                                              cwd: ticket.cwd, workspaceName: terminal.session.workspaceLabel, processDirectory: ticket.directory)
            let sourceText = Self.describe(from, target: terminal.session.id).map { $0 + "\n" } ?? ""
            let alert = AgentCommandHost.approvalAlert(request, callerDescription: sourceText + origin.explanation)
            let answer = try await showSheet(alert, id: id, window: window, terminal: terminal, origin: origin, deadline: deadline) {
                onShown()
                records[id]?.state = "awaiting_approval"
            }
            markApproval(id, by: "human", allowed: answer == .allow)
            if answer != .allow {
                decided = true
                try await approval.cancel(ticket, denied: true)
                throw AgentCommandHost.Denied()
            }
            try check()
            try await store.appendDurably(event: "workspace_command_approved", session: eventSession, provenance: "host",
                fields: ["request_id": id, "workspace_instance": approval.instance, "workspace_attachment": approval.attachment,
                         "directory_sha256": AgentEventStore.digest(ticket.directory)])
            try check()
            let receipt = try await approval.dispatch(ticket, peer: peer, scope: scope)
            decided = true
            do {
                try await store.appendDurably(event: "workspace_input_queued", session: eventSession, provenance: "host",
                                              fields: ["request_id": id, "completion_untrusted": true])
            } catch {
                failure = error.localizedDescription
                throw AgentCommandHost.DispatchUnknown(cause: error)
            }
            terminal.poll()
            return receipt
        } catch {
            // Cancel refers only to the unconsumed ticket. A missing receipt
            // can never lead to a second Allow or a release of a new lease.
            if !decided, !(error is AgentCommandHost.DispatchUnknown), approval.connected {
                try? await approval.cancel(ticket, denied: false)
            }
            terminal.poll()
            throw error
        }
    }

    // MARK: Agent permission decisions

    /// An agent's own permission prompt, answered in AkiTTY. The agent runs the tool itself; AkiTTY never writes input.
    struct PermissionRequest {
        let agent: String
        let tool: String
        let command: String
        let cwd: String?
        let reason: String?
        var canRemember = false

        var approvalFingerprint: String? {
            // Persist only a bounded, fully displayed absolute directory and compare the UTF-8 bytes exactly.
            guard canRemember, HookAgent(rawValue: agent) != nil, tool == "Bash", let cwd, cwd.hasPrefix("/"),
                  cwd.utf8.count <= 512, !cwd.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
                  }) else { return nil }
            return AgentEventStore.digest([agent, tool, cwd, command].joined(separator: "\0"))
        }
    }
    nonisolated static let agentNames = [
        "claude-code": "Claude Code", "codex": "Codex", "ax-code": "AX Code",
        "grok": "Grok", "muse": "Muse Code", "kimi": "Kimi Code", "agy": "AGY",
    ]
    /// Shell commands shown for a decision may span lines, but no other control or invisible formatting character.
    static func validateDecisionCommand(_ command: String) throws {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, command.utf8.count <= 4096,
              !command.unicodeScalars.contains(where: { ($0 != "\n" && $0 != "\t" && CharacterSet.controlCharacters.contains($0)) || $0.properties.generalCategory == .format }) else {
            throw AkittyError.core("Command must be at most 4096 bytes without control characters other than line breaks and tabs, or invisible formatting characters.")
        }
    }
    private static let alwaysAllowButton = NSUserInterfaceItemIdentifier("AgentPermissionAlwaysAllow")
    enum PermissionTarget {
        case terminal(UInt64), localWorkspace(String), sshWorkspace(String)
    }
    static func decisionAlert(_ request: PermissionRequest, target: PermissionTarget, offerAlwaysAllow: Bool = false) -> NSAlert {
        let location: String, ssh: Bool, canRemember: Bool
        switch target {
        case .terminal(let pane):
            location = "Terminal \(pane)"; ssh = false; canRemember = offerAlwaysAllow
        case .localWorkspace(let label):
            location = "Local workspace \(label) on this Mac"; ssh = false; canRemember = false
        case .sshWorkspace(let label):
            location = "SSH workspace \(label) · Preview"; ssh = true; canRemember = false
        }
        let name = agentNames[request.agent] ?? request.agent
        let alert = NSAlert(); alert.messageText = "Allow \(name) to run this \(request.tool) command?"
        let reason = request.reason.map { "\nReason given by \(name): \(ProgramStatusRecord.displayText(String($0.prefix(300))))" } ?? ""
        alert.informativeText = "\(location)\nDirectory reported by \(name): \(request.cwd.map { ProgramStatusRecord.displayText(String($0.prefix(512))) } ?? "unknown")\(reason)"
        let allow = alert.addButton(withTitle: "Allow Once")
        allow.keyEquivalent = ""
        allow.setAccessibilityHelp("Answer \(name)'s permission prompt with allow, once. \(name) runs the command itself.")
        if canRemember {
            let always = alert.addButton(withTitle: "Always Allow")
            always.identifier = alwaysAllowButton
            always.keyEquivalent = ""
            always.setAccessibilityHelp("Allow this exact command from \(name) in the displayed directory on future requests.")
        }
        let deny = alert.addButton(withTitle: "Deny")
        deny.keyEquivalent = "\r"
        alert.window.defaultButtonCell = deny.cell as? NSButtonCell
        alert.window.initialFirstResponder = deny
        deny.setAccessibilityHelp("Answer \(name)'s permission prompt with deny.")
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 140))
        text.isEditable = false; text.isSelectable = true; text.isVerticallyResizable = true
        text.isHorizontallyResizable = false; text.textContainer?.widthTracksTextView = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular); text.string = request.command
        text.setAccessibilityLabel("Complete exact command")
        let scroll = NSScrollView(frame: text.frame); scroll.hasVerticalScroller = true; scroll.documentView = text
        let note = NSTextField(wrappingLabelWithString: ssh
            ? "The remote helper reports a request from this pane. The agent on the SSH host runs the command. AkiTTY only returns your answer to the waiting hook. Agent identity, directory and reason are unverified."
            : "\(name) asked from a process running in this terminal. \(name) runs the command itself, under its own sandbox and permission settings; AkiTTY only returns your answer and sends no input. The agent's identity, directory and reason are not verified.")
        var views: [NSView] = [scroll, note]
        if canRemember {
            views.append(NSTextField(wrappingLabelWithString: "Always Allow saves this exact command for \(name) in the displayed directory. Clear saved approvals in Settings → Agents."))
        }
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading
        scroll.widthAnchor.constraint(equalToConstant: 480).isActive = true; scroll.heightAnchor.constraint(equalToConstant: 140).isActive = true
        alert.accessoryView = stack
        return alert
    }
    /// Queues an agent's permission prompt behind the pane's other requests and returns the human's answer.
    /// A timeout, cancellation or unshown sheet is not an answer: it throws, so the agent falls back to its own prompt.
    func decide(_ request: PermissionRequest, in terminal: TerminalView, origin: Origin, requestID: String? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        try Self.validateDecisionCommand(request.command)
        if let permission = origin.remote, !permission.matches(request) { throw Self.cancelledApproval }
        let target: PermissionTarget
        if origin.remote != nil {
            guard let label = terminal.session.workspaceLabel, terminal.session.workspace?.host != nil,
                  terminal.session.workspacePane != nil else { throw Self.cancelledApproval }
            target = .sshWorkspace(label)
        } else if let label = terminal.session.workspaceLabel {
            guard terminal.session.workspace?.host == nil else { throw Self.cancelledApproval }
            target = .localWorkspace(label)
        } else {
            target = .terminal(terminal.session.id)
        }
        let fingerprint = terminal.session.workspace == nil ? request.approvalFingerprint : nil
        let (id, deadline) = try admit(requestID: requestID, terminal: terminal, origin: origin)
        records[id]?.decision = true
        records[id]?.reportedAgent = Self.agentNames[request.agent]
        var prompted = false
        var reserved: ObjectIdentifier?
        var outcome = "failed"
        defer { release(id, reserved: reserved, prompted: prompted, outcome: outcome) }
        startRecording(); register(terminal)
        let eventSession = origin.remote?.eventSession ?? sessions[terminal.session.id] ?? "unknown"
        do {
            return try await withTaskCancellationHandler {
                // The agent's pane is busy running the agent, so neither a ready prompt nor a free lease is required.
                let window = try await waitForTurn(id: id, terminal: terminal, origin: origin, deadline: deadline, requireUnleased: false)
                let key = ObjectIdentifier(window); reserved = key; reservedWindows.insert(key)
                try await store.appendDurably(event: "permission_requested", session: eventSession, provenance: "host",
                    fields: origin.fields.merging(["pane_session_id": terminal.session.id, "request_id": id, "agent_reported": request.agent, "tool": request.tool,
                                                   "command_sha256": AgentEventStore.digest(request.command), "command_bytes": request.command.utf8.count]) { _, value in value })
                try Task.checkCancellation()
                guard !stopped, origin.isValid(enabled: enabled), !terminal.isShutdown, terminal.window === window else {
                    throw Self.cancelledApproval
                }
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw Self.expiredApproval }
                try await validateWorkspaceHook(id, terminal: terminal, origin: origin)
                let fromSavedRule = fingerprint.map(savedApprovals.contains) ?? false
                let answer: Answer
                if fromSavedRule {
                    answer = .allow
                } else {
                    let alert = Self.decisionAlert(request, target: target,
                                                   offerAlwaysAllow: fingerprint != nil && savedApprovals.count < SavedAgentApprovals.limit)
                    answer = try await showSheet(alert, id: id, window: window, terminal: terminal, origin: origin, deadline: deadline) {
                        prompted = true
                        records[id]?.state = "awaiting_approval"
                    }
                }
                let allowed = answer.allows
                outcome = allowed ? "allowed" : "denied"
                markApproval(id, by: fromSavedRule ? "saved_rule" : "human", allowed: allowed)
                let approvalFields = records[id]?.approvalFields ?? [:]
                let choice = origin.remote == nil ? (allowed ? "permission_allowed" : "permission_denied") : "ssh_permission_chosen"
                do { try await store.appendDurably(event: choice, session: eventSession, provenance: "host", fields: approvalFields.merging(["request_id": id]) { _, new in new }) }
                catch {
                    // A human Deny stands even if it could not be recorded; an unrecorded Allow fails closed.
                    failure = error.localizedDescription
                    if allowed { outcome = "failed"; throw error }
                }
                if allowed {
                    do { try await validateWorkspaceHook(id, terminal: terminal, origin: origin) }
                    catch {
                        later("workspace_permission_withheld", session: eventSession, provenance: "host", fields: ["request_id": id])
                        throw error
                    }
                }
                if let permission = origin.remote {
                    try Task.checkCancellation()
                    guard !stopped, currentAttachment(id, terminal), includes(terminal, for: origin),
                          terminal.window === window, ProcessInfo.processInfo.systemUptime < deadline else {
                        throw Self.cancelledApproval
                    }
                    let delivery = try? await permission.answer(allowed)
                    guard permission.attempted, delivery != .cancelled else { throw Self.cancelledApproval }
                    if delivery != .sent {
                        // A lost acknowledgement can follow successful delivery. Do not send a second decision.
                        outcome = "outcome_unknown"
                        later("ssh_permission_unconfirmed", session: eventSession, provenance: "host", fields: ["request_id": id])
                        throw AkittyError.core("SSH permission delivery is unconfirmed. Check the original pane's receipt.")
                    }
                    later("ssh_permission_sent", session: eventSession, provenance: "host", fields: ["request_id": id])
                }
                if answer == .alwaysAllow, let fingerprint {
                    do { try savedApprovals.save(fingerprint) }
                    catch {
                        // The current request was already approved and logged; do not turn it into a failure.
                        later("saved_approval_failed", session: eventSession, provenance: "host",
                              fields: ["request_id": id, "error": error.localizedDescription])
                    }
                }
                let fields: [String: Any] = ["decision": allowed ? "allow" : "deny", "request_id": id, "executor": request.agent, "akitty_sent_input": false]
                return fields.merging(approvalFields) { _, new in new }
            } onCancel: {
                Task { @MainActor [weak self] in self?.endSheet(id) }
            }
        } catch {
            throw await conclude(error, id: id, eventSession: eventSession, outcome: &outcome)
        }
    }
    private func validateWorkspaceHook(_ id: String, terminal: TerminalView, origin: Origin) async throws {
        if origin.remote != nil {
            guard !stopped, failure == nil, currentAttachment(id, terminal), includes(terminal, for: origin) else {
                throw Self.cancelledApproval
            }
            return
        }
        guard let approval = terminal.session.workspaceApproval else { return }
        try await approval.check()
        try Task.checkCancellation()
        guard case .localProcess(let peer) = origin, enabled, !stopped, failure == nil,
              pane(for: peer) === terminal else { throw Self.cancelledApproval }
        try checkAttachment(id, terminal)
    }

    /// A detached or exited PTY may have had its device number recycled.
    /// Reject an ambiguous match rather than routing to the first pane.
    func pane(for peer: LocalPeer) -> TerminalView? {
        guard let device = peer.controllingTerminal else { return nil }
        let matches = source().filter { terminal in
            guard !terminal.isShutdown, let state = observation(terminal), state.exited != true else { return false }
            return state.tty_device == device
        }
        return matches.count == 1 ? matches.first : nil
    }

    // MARK: Agent session reports

    /// What an agent reported about its conversation in a pane. Unverified: any program in the pane could send it.
    struct AgentSession: Equatable {
        let agent: String
        let sessionID: String
        var ended: Bool
        var reported: Date
    }
    private(set) var agentSessions: [UInt64: AgentSession] = [:]
    private struct ReportOrder { let sequence: UInt64; let reported: Date }
    private var reportOrders: [UInt64: [String: ReportOrder]] = [:]
    private var agentSessionReporters: [UInt64: String] = [:]
    private var agentReportEpochs: [UInt64: (started: UInt64, key: String)] = [:]
    private var reporterEpochCounter: [UInt64: UInt64] = [:]
    private var issuedReporterEpochs: [UInt64: [String: UInt64]] = [:]
    private static let reportOrderLimit = 32
    func agentSession(for sessionID: UInt64) -> AgentSession? { agentSessions[sessionID] }
    nonisolated static func isValidAgentSessionID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "-_.".unicodeScalars.contains($0) }
    }
    /// The newest conversation `agent` reported in any open pane, e.g. "01a1f59f… in pane 3, 2 min ago".
    func lastReport(agent: String, now: Date = Date()) -> String? {
        guard let (pane, session) = agentSessions.filter({ $0.value.agent == agent }).max(by: { $0.value.reported < $1.value.reported }) else { return nil }
        let id = "\(session.sessionID.prefix(8))\(session.sessionID.count > 8 ? "…" : "")"
        let age = Int(max(0, now.timeIntervalSince(session.reported)))
        let when = age < 60 ? "just now" : age < 3600 ? "\(age / 60) min ago" : "\(age / 3600) h ago"
        return "\(id) in pane \(pane)\(session.ended ? " (ended)" : ""), \(when)"
    }
    /// Called after each accepted session report, so a saved workspace keeps the newest conversation IDs.
    var onAgentSessionReport: (() -> Void)?
    func beginAXCodeReport(reporter id: String, in terminal: TerminalView) throws -> String {
        let pane = terminal.session.id, key = "ax-code/\(id)"
        if let existing = issuedReporterEpochs[pane]?[key] { return String(existing) }
        let current = reporterEpochCounter[pane] ?? 0
        guard current < UInt64.max else { throw AkittyError.core("AX Code reporter epochs are exhausted for this pane.") }
        var issued = issuedReporterEpochs[pane] ?? [:]
        if issued.count >= Self.reportOrderLimit {
            guard let oldest = issued.filter({ $0.key != agentSessionReporters[pane] }).min(by: { $0.value < $1.value }) else {
                throw AkittyError.core("Too many active AX Code reporters in this pane.")
            }
            issued.removeValue(forKey: oldest.key)
            // Retire the same epoch in all three bounded maps. Sequence numbers
            // from different reporters cannot tell us which reporter to evict.
            activitySequences[pane]?.removeValue(forKey: oldest.key)
            reportOrders[pane]?.removeValue(forKey: oldest.key)
            if deferredActivity[pane]?.key == oldest.key { deferredActivity.removeValue(forKey: pane) }
        }
        let next = current + 1; reporterEpochCounter[pane] = next; issued[key] = next
        issuedReporterEpochs[pane] = issued
        return String(next)
    }
    func report(agent: String, event: String, sessionID: String, in terminal: TerminalView, reporter: (id: String, sequence: UInt64, started: UInt64)? = nil) {
        let pane = terminal.session.id
        let reporterKey = reporter.map { "\(agent)/\($0.id)" }
        if let reporter, let reporterKey {
            if let floor = agentReportEpochs[pane] {
                let candidate = (reporter.started, reporterKey)
                let current = agentSessionReporters[pane]
                if current == nil && candidate < floor || current != nil && current != reporterKey && candidate < floor { return }
                // A legacy start took ownership after the last sequenced reporter, even if it resumed the same ID.
                if event == "session_end", current == nil, candidate == (floor.started, floor.key),
                   agentSessions[pane]?.ended == false { return }
            }
            var orders = reportOrders[pane] ?? [:]
            if let previous = orders[reporterKey], reporter.sequence <= previous.sequence { return }
            if orders[reporterKey] == nil, orders.count >= Self.reportOrderLimit {
                // Epoch comparison still rejects an evicted reporter; keep the current reporter's sequence too.
                guard let oldest = orders.filter({ $0.key != agentSessionReporters[pane] }).min(by: { $0.value.reported < $1.value.reported }) else { return }
                orders.removeValue(forKey: oldest.key)
            }
            orders[reporterKey] = ReportOrder(sequence: reporter.sequence, reported: Date())
            reportOrders[pane] = orders
            if agentSessions[pane] != nil, agentSessionReporters[pane] != reporterKey {
                terminal.agentAttention = AgentAttention()
                terminal.setAgentActivity(nil)
            }
            // A newer reporter's end is authoritative even if its start was lost; an older one cannot end a resume.
            agentSessionReporters[pane] = reporterKey
            let candidate = (reporter.started, reporterKey)
            if let floor = agentReportEpochs[pane] { agentReportEpochs[pane] = candidate < floor ? floor : candidate }
            else { agentReportEpochs[pane] = candidate }
        }
        let previousSession = agentSessions[pane]
        if let reporterKey, terminal.agentInputHint != nil, deferredActivity[pane]?.key == reporterKey {
            deferredActivity.removeValue(forKey: pane)
        }
        if let reporter, let reporterKey, let sequence = activitySequences[pane]?[reporterKey], sequence > reporter.sequence,
           terminal.agentInputHint == nil,
           let receipt = terminal.lastAgentReport, receipt.agent == previousSession?.agent, receipt.sessionID == previousSession?.sessionID {
            let candidate = (reporter.started, reporterKey, sequence)
            if deferredActivity[pane].map({ candidate > ($0.epoch, $0.key, $0.sequence) }) ?? true {
                // An older lifecycle report can end or switch conversations after a newer activity
                // already arrived. Keep that receipt so a later matching start can restore it.
                deferredActivity[pane] = DeferredActivity(key: reporterKey, epoch: reporter.started, sequence: sequence, receipt: receipt)
            }
        }
        if event == "session_end" {
            if reporter == nil {
                guard let current = agentSessions[pane], current.sessionID == sessionID, current.agent == agent,
                      agentSessionReporters[pane] == nil else { return }
                agentSessions[pane]?.ended = true; agentSessions[pane]?.reported = Date()
            } else { agentSessions[pane] = AgentSession(agent: agent, sessionID: sessionID, ended: true, reported: Date()) }
        } else {
            let incoming = AgentAttention.Conversation(agent: agent, id: sessionID)
            let previousOwner = agentSessionReporters[pane]
            let legacyTakeover = reporter == nil && previousOwner != nil
            if legacyTakeover, let previousOwner, let sequence = activitySequences[pane]?[previousOwner],
               let order = reportOrders[pane]?[previousOwner], sequence > order.sequence {
                // Preserve a floor across the handoff. A delayed lifecycle message from
                // before the last activity cannot reclaim the pane from the legacy owner.
                reportOrders[pane]?[previousOwner] = ReportOrder(sequence: sequence, reported: order.reported)
            }
            if legacyTakeover || terminal.agentAttention.conversation.map({ $0 != incoming }) == true {
                terminal.agentAttention = AgentAttention()
                terminal.setAgentActivity(nil)
            }
            agentSessions[pane] = AgentSession(agent: agent, sessionID: sessionID, ended: false, reported: Date())
            if reporter == nil { agentSessionReporters[pane] = nil }
        }
        if event == "session_start" || reporter != nil && resumeOffers[pane]?.conversation.agent == agent && resumeOffers[pane]?.conversation.sessionID == sessionID,
           let offer = resumeOffers[pane] {
            // Only the conversation the human chose, reported by the same agent in this pane, counts as resumed,
            // including a late report or one the human started by typing the command themselves.
            if offer.conversation.agent == agent && offer.conversation.sessionID == sessionID {
                if offer.state != .resumed {
                    resumeOffers[pane]?.state = .resumed
                    persist(event: "agent_session_resumed", id: pane, provenance: "program_untrusted", fields: ["agent_reported": agent])
                }
            } else if offer.state != .offered && offer.state != .resumed {
                // A different conversation started while (or after failing at) resuming: keep the chosen one to retry.
                resumeOffers[pane]?.state = .unconfirmed
            } else { resumeOffers.removeValue(forKey: pane) }
        }
        persist(event: event == "session_end" ? "agent_session_ended" : "agent_session_reported", id: pane, provenance: "program_untrusted", fields: ["agent_reported": agent])
        // An ended conversation has no open turn.
        if event == "session_end" {
            // A sequenced end can overtake the start of a different conversation.
            // An unsequenced duplicate end must leave another turn alone.
            if terminal.agentAttention.conversation == .init(agent: agent, id: sessionID) {
                terminal.agentAttention.report("idle", visible: false)
                terminal.setAgentActivity(nil)
            } else if reporter != nil {
                terminal.agentAttention = AgentAttention()
                terminal.setAgentActivity(nil)
            }
        }
        if let reporter, let reporterKey, let deferred = deferredActivity[pane] {
            let epoch = (reporter.started, reporterKey)
            let deferredEpoch = (deferred.epoch, deferred.key)
            if deferredEpoch < epoch || (deferredEpoch == epoch && deferred.sequence <= reporter.sequence) {
                deferredActivity.removeValue(forKey: pane)
            } else if event == "session_start", deferredEpoch == epoch, deferred.receipt.sessionID == sessionID {
                deferredActivity.removeValue(forKey: pane)
                if activitySequences[pane]?[reporterKey] == deferred.sequence, terminal.agentInputHint == nil {
                    applyActivity(deferred.receipt, in: terminal)
                }
            }
        }
        onAgentSessionReport?()
        onOverviewChange?()
        NotificationCenter.default.post(name: .agentConversationReported, object: nil)
    }

    // MARK: Agent turn activity

    /// Turn activity events a hook can report: `done` and `idle` close the turn.
    nonisolated static let activityEvents: Set<String> = ["working", "waiting", "done", "error", "idle"]
    /// The newest activity sequence each AX Code reporter sent per pane. Its companions finish in any order.
    private var activitySequences: [UInt64: [String: UInt64]] = [:]
    private struct DeferredActivity {
        let key: String
        let epoch: UInt64
        let sequence: UInt64
        let receipt: AgentActivityReceipt
    }
    /// Keep the newest event that overtook its session start, bounded to one per pane.
    private var deferredActivity: [UInt64: DeferredActivity] = [:]
    /// Marks the pane's tab with what its agent reported about the current turn. A finished turn clears the mark,
    /// and the window shows a finished dot when the tab was out of view. Unverified, so it only changes the display.
    func reportActivity(agent: String, event: String, sessionID: String, in terminal: TerminalView, reporter: (id: String, sequence: UInt64, started: UInt64)? = nil,
                        received: ContinuousClock.Instant = .now) {
        guard Self.activityEvents.contains(event) else { return }
        let receipt = AgentActivityReceipt(agent: agent, sessionID: sessionID, event: event, received: received)
        let pane = terminal.session.id
        let reporterKey = reporter.map { "\(agent)/\($0.id)" }
        if let reporter, let key = reporterKey {
            if let floor = agentReportEpochs[pane], (reporter.started, key) < (floor.started, floor.key) { return }
            if let lifecycle = reportOrders[pane]?[key], reporter.sequence <= lifecycle.sequence { return }
            var sequences = activitySequences[pane] ?? [:]
            if let last = sequences[key], reporter.sequence <= last { return }
            if sequences[key] == nil, sequences.count >= Self.reportOrderLimit, let oldest = sequences.min(by: { $0.value < $1.value }) {
                sequences.removeValue(forKey: oldest.key)
            }
            sequences[key] = reporter.sequence; activitySequences[pane] = sequences
        }
        // AX Code sends start before activity, but its companions can arrive
        // out of order, including on the very first turn in a new pane.
        let current = agentSessions[pane]
        let matches = current?.agent == agent && current?.sessionID == sessionID
        let live = current?.ended == false
        if let reporter, let key = reporterKey {
            guard live, matches, agentSessionReporters[pane] == key else {
                let candidate = (reporter.started, key, reporter.sequence)
                if deferredActivity[pane].map({ candidate > ($0.epoch, $0.key, $0.sequence) }) ?? true {
                    deferredActivity[pane] = DeferredActivity(key: key, epoch: reporter.started, sequence: reporter.sequence, receipt: receipt)
                }
                return
            }
        } else if live {
            guard matches, agentSessionReporters[pane] == nil else { return }
        } else if matches { return }
        applyActivity(receipt, in: terminal)
    }

    private func applyActivity(_ receipt: AgentActivityReceipt, in terminal: TerminalView) {
        guard !terminal.workspaceDisconnectReported, terminal.snapshot?.exited != true else { return }
        let (agent, event, sessionID) = (receipt.agent, receipt.event, receipt.sessionID)
        let conversation = AgentAttention.Conversation(agent: agent, id: sessionID)
        if let previous = terminal.agentAttention.conversation, event == "done" || event == "idle", previous != conversation { return }
        terminal.agentAttention.report(event, visible: terminal.window?.isKeyWindow == true && terminal.window?.firstResponder === terminal,
                                       conversation: conversation)
        let state = AgentActivityReport.State(rawValue: event)
        let previous = terminal.agentActivity?.state
        // Refresh the receipt even when the tab mark and event log need no change.
        terminal.setAgentActivity(state.map { AgentActivityReport(agent: agent, sessionID: sessionID, state: $0) }, receipt: receipt)
        onOverviewChange?()
        guard state != previous else { return }
        persist(event: "agent_activity_reported", id: terminal.session.id, provenance: "program_untrusted", fields: ["agent_reported": agent, "activity": event])
        // A waiting agent asks for the person, like an approval: bounce the Dock once when AkiTTY is in the background.
        if state == .waiting, NSApp?.isActive == false { NSApp?.requestUserAttention(.informationalRequest) }
    }

    // MARK: Resuming a conversation after a restart

    enum ResumeState: Equatable {
        /// Restored from the saved workspace; nothing has been started.
        case offered
        /// The resume command was typed at the human's request; waiting for the agent to report the same ID.
        case started(TimeInterval)
        /// The agent reported the same conversation ID in this pane.
        case resumed
        /// The agent did not report the conversation in time (missing CLI, deleted conversation, hooks off, …).
        case unconfirmed
    }
    struct ResumeOffer: Equatable {
        let conversation: AgentConversation
        var state: ResumeState
    }
    private(set) var resumeOffers: [UInt64: ResumeOffer] = [:]
    /// How long a started resume may take before it is shown as not confirmed.
    var resumeConfirmationTimeout: TimeInterval = 30
    /// Types into the pane's PTY; tests replace it because headless panes have none.
    var typeInput: (TerminalView, String) throws -> Void = { try $0.session.input($1, paste: false) }
    func resumeOffer(for pane: UInt64) -> ResumeOffer? { resumeOffers[pane] }
    func offerResume(_ conversation: AgentConversation, in terminal: TerminalView) {
        guard conversation.isResumable, !terminal.isShutdown else { return }
        resumeOffers[terminal.session.id] = ResumeOffer(conversation: conversation, state: .offered)
    }
    /// The conversation a saved workspace keeps for this pane: the one its agent last reported, or a restored one
    /// the human has not resumed yet. Nil when there is none AkiTTY can resume.
    func conversation(for terminal: TerminalView) -> AgentConversation? {
        let pane = terminal.session.id
        if let session = agentSessions[pane] {
            let value = AgentConversation(agent: session.agent, sessionID: session.sessionID, reported: session.reported.timeIntervalSince1970)
            return value.isResumable ? value : nil
        }
        return resumeOffers[pane]?.conversation
    }
    func canResume(_ terminal: TerminalView) -> Bool {
        guard !terminal.isShutdown, let offer = resumeOffers[terminal.session.id] else { return false }
        if case .started = offer.state { return false }
        return offer.state != .resumed
    }
    /// The human chose Resume: type the agent's resume command at this pane's idle shell prompt. Never automatic.
    func resume(in terminal: TerminalView) throws {
        let pane = terminal.session.id
        guard let offer = resumeOffers[pane], canResume(terminal), let command = offer.conversation.resumeCommand else {
            throw AkittyError.core("This pane has no agent conversation to resume.")
        }
        guard !terminal.isShutdown, let state = try? terminal.session.shellState(), state.exited != true, state.control?.agent != true,
              state.shell?.ready == true, state.control?.prompt_edited != true else {
            throw AkittyError.core("Resume needs this pane's shell at an empty, idle prompt with shell integration, and its input under your control.")
        }
        if let task = terminal.agentTask?.task {
            guard task.hasOriginalCheckout, let cwd = state.shell?.cwd, task.containsDirectory(cwd) else {
                throw AkittyError.core("Return to the original task worktree before resuming this conversation.")
            }
        }
        // Ctrl-U first, as approved dispatch does: typeahead must never prefix the resume command.
        try typeInput(terminal, "\u{15}" + command + "\r")
        let started = ProcessInfo.processInfo.systemUptime
        resumeOffers[pane]?.state = .started(started)
        persist(event: "agent_resume_started", id: pane, fields: ["agent": offer.conversation.agent])
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, self?.resumeConfirmationTimeout ?? 30) * 1_000_000_000))
            guard let self, self.resumeOffers[pane]?.state == .started(started) else { return }
            self.resumeOffers[pane]?.state = .unconfirmed
        }
    }
    /// Describes the pane's conversation for Agent Overview, including where a resume stands.
    func describeConversation(for pane: UInt64) -> String? {
        if let offer = resumeOffers[pane] {
            let base = AgentOverviewRow.describe(AgentSession(agent: offer.conversation.agent, sessionID: offer.conversation.sessionID, ended: false, reported: Date()))
            switch offer.state {
            case .offered: return base + " (can resume)"
            case .started: return base + " (resuming…)"
            case .resumed:
                if let session = agentSessions[pane], session.sessionID != offer.conversation.sessionID || session.ended { return AgentOverviewRow.describe(session) }
                return base + " (resumed)"
            case .unconfirmed: return base + " (resume not confirmed)"
            }
        }
        return agentSessions[pane].map(AgentOverviewRow.describe)
    }
    /// Creates one ordinary terminal window using human-configured defaults. Caller data can never
    /// select a startup program, profile, environment or directory, or supply initial terminal input.
    private func requestNewPane(peer: LocalPeer) async throws -> [String: Any] {
        guard let paneApprovalWindow, let openDefaultPane else {
            throw AkittyError.core("Opening panes is unavailable in this AkiTTY instance.")
        }
        guard failure == nil else { throw AkittyError.core("Event recording failed; restart AkiTTY after restoring event storage.") }
        let busy = RequestFailure(message: "Another approval is being presented or the approval queue is full. No pane was opened.",
                                  requestID: nil, code: "busy")
        guard openingPaneID == nil, pendingCount < Self.appLimit, presented.isEmpty, reservedWindows.isEmpty else { throw busy }
        let id = UUID().uuidString, deadline = ProcessInfo.processInfo.systemUptime + requestTimeout
        let origin = Origin.localProcess(peer)
        let fields = origin.fields.merging(["request_id": id]) { _, value in value }
        openingPaneID = id
        inFlight += 1
        defer {
            if openingPaneID == id { openingPaneID = nil }
            presented.removeValue(forKey: id)
            inFlight -= 1
        }
        func checkCaller() throws {
            guard !Task.isCancelled, origin.isValid(enabled: enabled), !stopped else { throw CancellationError() }
        }
        var opened = false
        do {
            try await store.appendDurably(event: "pane_open_requested", session: "app", provenance: "host", fields: fields)
            try checkCaller()
            guard deadline - ProcessInfo.processInfo.systemUptime >= minimumReviewTime else { throw Self.expiredApproval }
            guard presented.isEmpty, reservedWindows.isEmpty else { throw busy }
            guard let window = paneApprovalWindow() else { throw AkittyError.core("The approval window is unavailable.") }
            let key = ObjectIdentifier(window)
            guard window.attachedSheet == nil, ProcessInfo.processInfo.systemUptime >= windowReadyTime[key] ?? 0 else { throw busy }

            let alert = NSAlert()
            alert.messageText = "Open a terminal for a local request?"
            alert.informativeText = "Local process \(peer.pid) asked to open a new AkiTTY window with your default shell and starting folder. The shell runs its usual startup. Any command request needs its own approval."
            alert.addButton(withTitle: "Open Terminal"); alert.addButton(withTitle: "Deny")
            alert.buttons[0].keyEquivalent = ""
            alert.window.defaultButtonCell = alert.buttons[1].cell as? NSButtonCell
            alert.window.initialFirstResponder = alert.buttons[1]
            presented[id] = Presented(window: window, sheet: alert.window, local: true)
            window.windowController?.showWindow(nil)
            Self.raise(window)
            let answer = await withTaskCancellationHandler {
                await Self.answer(alert, in: window, deadline: .init(uptime: deadline, workspace: nil),
                                  raisesSheet: true, showsCountdown: true) { [weak self] in
                    guard let self else { return false }
                    return !self.stopped && origin.isValid(enabled: self.enabled) && window.isVisible
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.endSheet(id) }
            }
            coolDown(window: key)
            presented.removeValue(forKey: id)
            switch answer {
            case .deny:
                throw RequestFailure(message: "Terminal creation denied by the person reviewing it.", requestID: nil, code: "denied")
            case .expired: throw Self.expiredApproval
            case .unanswered, .alwaysAllow: throw Self.cancelledApproval
            case .allow: break
            }

            try checkCaller()
            try await store.appendDurably(event: "pane_open_allowed", session: "app", provenance: "host", fields: fields)
            try checkCaller()
            guard failure == nil else { throw AkittyError.core("Event recording failed before opening the terminal.") }
            let terminal = try openDefaultPane()
            opened = true
            openingPaneID = nil
            let readyDeadline = ProcessInfo.processInfo.systemUptime + 5
            while true {
                try checkCaller()
                guard !terminal.isShutdown, source().contains(where: { $0 === terminal }) else {
                    throw AkittyError.core("The new terminal closed before its pane ID could be returned.")
                }
                let ready = (try? terminal.session.shellState())?.readyForAgentCommand == true
                if ready || !terminal.shellIntegrated || ProcessInfo.processInfo.systemUptime >= readyDeadline {
                    return ["pane": paneID(terminal), "shell_ready": ready]
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        } catch {
            let code: String, message: String
            if error is CancellationError {
                code = "cancelled"
                message = opened
                    ? "The reply was cancelled after a terminal opened. Check list before requesting another."
                    : "The request was cancelled before a terminal opened."
            } else {
                code = (error as? RequestFailure)?.code ?? (error as? QueueEnd)?.state ?? "failed"
                message = error.localizedDescription
            }
            later("pane_open_\(code)", session: "app", provenance: "host", fields: fields)
            throw RequestFailure(message: message, requestID: nil, code: code)
        }
    }
    private func paneListing(_ terminal: TerminalView, hasTrustedClients: Bool) -> [String: Any] {
        let workspace = terminal.session.workspace
        let stale = terminal.workspaceDisplayState == .stale
        let shell = stale ? nil : observation(terminal)
        let title = stale ? "Terminal" : terminal.snapshot?.title ?? "Terminal"
        let requiresHuman = workspace != nil || !hasTrustedClients
        var item: [String: Any] = [
            "pane": paneID(terminal), "event_session": sessions[terminal.session.id] ?? "unknown",
            "title_untrusted": Self.boundedField(ProgramStatusRecord.displayText(title), escapedLimit: 128),
            "directory_untrusted": shell?.shell?.cwd.map { Self.boundedField(ProgramStatusRecord.displayText($0), escapedLimit: workspace == nil ? 512 : 384) } ?? NSNull(),
            "shell_ready": shell?.readyForAgentCommand == true,
            "input_agent_controlled": shell?.control?.agent ?? (terminal.snapshot?.control?.agent == true),
            "execution": requiresHuman ? "request_requires_human_approval" : "request_requires_host_approval",
            "ordinary_agent_operations": "observation_only",
        ]
        if let workspace { item["local_workspace"] = workspace.name }
        if let pane = terminal.session.workspacePane { item["workspace_pane"] = pane.id }
        // Preserve the last lease observation for older clients, but never
        // advertise a ready prompt from a screen the host could not refresh.
        if stale { item["workspace_screen_stale"] = true }
        return item
    }

    func paneListings(_ panes: [TerminalView], offset: Int) -> [[String: Any]] {
        let hasTrustedClients = !trustedClients.isEmpty
        return panes.dropFirst(offset).prefix(16).map { paneListing($0, hasTrustedClients: hasTrustedClients) }
    }

    func handle(_ data: Data, peer: LocalPeer) async -> Data {
        var suppliedID: String?
        do {
            guard enabled, peer.connected else { throw AkittyError.core("Local requests are disabled or the caller disconnected.") }
            guard let input = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = input["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
                  let operation = input["op"] as? String else { throw AkittyError.core("Invalid local request schema.") }
            let panes = source()
            let result: [String: Any]
            if operation == "list", Set(input.keys).isSubset(of: ["version", "op", "offset"]) {
                let offset: Int
                if let number = input["offset"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == Double(number.intValue), (0...96).contains(number.intValue) { offset = number.intValue }
                else if input["offset"] == nil { offset = 0 }
                else { throw AkittyError.core("Invalid pane-list offset.") }
                let callerPane = pane(for: peer)
                result = ["panes": paneListings(panes, offset: offset),
                "source_pane": callerPane.map { paneID($0) } ?? NSNull(),
                "next_offset": offset + 16 < panes.count ? offset + 16 : NSNull(), "total_panes": panes.count]
            } else if operation == "new_pane", Set(input.keys) == ["version", "op"] {
                result = try await requestNewPane(peer: peer)
            } else if operation == "status", Set(input.keys) == ["version", "op", "request_id"], let requestID = input["request_id"] as? String {
                guard Self.isValidRequestID(requestID) else { throw AkittyError.core("Invalid request_id.") }
                guard let state = status(of: requestID) else { throw AkittyError.core("Unknown request_id for this AkiTTY launch. Finished requests are kept for the most recent \(Self.finishedHistoryLimit).") }
                var updated = state
                if let record = records[requestID], record.state == "outcome_unknown",
                   await checkWorkspaceReceipt(for: record.historyKey) {
                    // Preserve the original transport outcome. This is only a
                    // later acknowledgement that the daemon queued the input.
                    updated["workspace_receipt"] = "dispatched"
                    updated["completion_untrusted"] = true
                }
                result = updated
            } else if operation == "request", Set(input.keys).isSubset(of: ["version", "op", "pane", "command", "request_id", "trust_token"]),
                      let supplied = input["pane"] as? String, let command = input["command"] as? String {
                let requestID: String?
                if input["request_id"] == nil { requestID = nil }
                else if let value = input["request_id"] as? String { requestID = value; if Self.isValidRequestID(value) { suppliedID = value } }
                else { throw AkittyError.core("Invalid request_id.") }
                let client: TrustedAgents.Client?
                if let value = input["trust_token"] {
                    guard let token = value as? String, let authenticated = trustedAgents.authenticate(token) else {
                        throw RequestFailure(message: "Trusted agent token is invalid, revoked, or from a different AkiTTY launch. No approval was granted.", requestID: suppliedID, code: "invalid_trust_token")
                    }
                    client = authenticated
                } else { client = nil }
                // An ID copied by hand from older list output can still carry JSON's `\/` escape (issue #26).
                let pane = supplied.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\/", with: "/")
                guard let terminal = panes.first(where: { paneID($0) == pane }) else {
                    throw AkittyError.core(pane.hasPrefix(instance + "/")
                        ? "Pane \(pane) is no longer open. Run list again and use a current pane value."
                        : "Pane identifier is from another AkiTTY launch or was copied incorrectly. Run list again and use a current pane value.")
                }
                result = try await request(command, in: terminal, origin: .localProcess(peer), requestID: requestID, source: source(for: peer), client: client)
            } else if operation == "decide", Set(input.keys).isSubset(of: ["version", "op", "agent", "tool", "command", "cwd", "reason", "request_id", "can_remember"]),
                      let agent = input["agent"] as? String, let tool = input["tool"] as? String, let command = input["command"] as? String {
                // Only agents with a permission hook ask for decisions; AX Code reports and requests, but never decides.
                guard HookAgent(rawValue: agent) != nil, tool == "Bash" else { throw AkittyError.core("Unsupported agent or tool; the agent keeps its own prompt.") }
                let cwd = input["cwd"], reason = input["reason"], suppliedRequestID = input["request_id"], canRemember = input["can_remember"]
                guard cwd == nil || cwd is String, reason == nil || reason is String, suppliedRequestID == nil || suppliedRequestID is String,
                      canRemember == nil || canRemember is Bool else { throw AkittyError.core("Invalid decide fields.") }
                if let value = suppliedRequestID as? String, Self.isValidRequestID(value) { suppliedID = value }
                guard let terminal = pane(for: peer) else {
                    throw AkittyError.core("The caller is not running inside an AkiTTY pane; the agent keeps its own prompt.")
                }
                result = try await decide(PermissionRequest(agent: agent, tool: tool, command: command, cwd: cwd as? String,
                                                            reason: reason as? String, canRemember: canRemember as? Bool == true),
                                          in: terminal, origin: .localProcess(peer), requestID: suppliedRequestID as? String)
            } else if operation == "reporter_begin", Set(input.keys) == ["version", "op", "reporter_id"], let id = input["reporter_id"] as? String {
                guard let uuid = UUID(uuidString: id) else { throw AkittyError.core("Invalid AX Code reporter ID.") }
                guard let terminal = pane(for: peer) else { throw AkittyError.core("The caller is not running inside an AkiTTY pane.") }
                result = ["epoch": try beginAXCodeReport(reporter: uuid.uuidString, in: terminal)]
            } else if operation == "report", Set(input.keys).isSubset(of: ["version", "op", "agent", "event", "session_id", "reporter_id", "reporter_sequence", "reporter_started"]),
                      let agent = input["agent"] as? String, let event = input["event"] as? String, let sessionID = input["session_id"] as? String {
                guard Self.agentNames[agent] != nil, ["session_start", "session_end"].contains(event) || Self.activityEvents.contains(event),
                      Self.isValidAgentSessionID(sessionID) else {
                    throw AkittyError.core("Invalid agent report.")
                }
                var reporter: (id: String, sequence: UInt64, started: UInt64)?
                if input["reporter_id"] != nil || input["reporter_sequence"] != nil || input["reporter_started"] != nil {
                    guard let id = input["reporter_id"] as? String, let uuid = UUID(uuidString: id),
                          let text = input["reporter_sequence"] as? String, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                          let sequence = UInt64(text), sequence > 0,
                          let epoch = input["reporter_started"] as? String, epoch.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                          let started = UInt64(epoch), started > 0 else {
                        throw AkittyError.core("Invalid agent report ordering metadata.")
                    }
                    reporter = (uuid.uuidString, sequence, started)
                }
                guard let terminal = pane(for: peer) else { throw AkittyError.core("The caller is not running inside an AkiTTY pane.") }
                if let reporter, issuedReporterEpochs[terminal.session.id]?["\(agent)/\(reporter.id)"] != reporter.started {
                    throw AkittyError.core("Agent report epoch was not issued to this reporter.")
                }
                if Self.activityEvents.contains(event) { reportActivity(agent: agent, event: event, sessionID: sessionID, in: terminal, reporter: reporter) }
                else { report(agent: agent, event: event, sessionID: sessionID, in: terminal, reporter: reporter) }
                result = ["recorded": true, "pane": paneID(terminal)]
            } else if ["request", "list", "new_pane", "status", "decide", "report", "reporter_begin"].contains(operation) {
                throw AkittyError.core("Unknown or missing fields for \(operation). See akitty-agent usage.")
            } else { throw AkittyError.core("Unsupported request operation.") }
            return try JSONSerialization.data(withJSONObject: ["version": 1, "ok": true, "data": result], options: [.sortedKeys, .withoutEscapingSlashes])
        } catch {
            collectAll(drain: true)
            let cancelled = error is CancellationError
            let failure = error as? RequestFailure
            let code = failure?.code ?? (error as? QueueEnd)?.code ?? (cancelled ? "cancelled" : "rejected")
            let message = cancelled ? "Request was cancelled before completion." : error.localizedDescription
            var envelope: [String: Any] = ["version": 1, "ok": false, "error": message, "error_code": code]
            if let id = failure?.requestID ?? suppliedID { envelope["request_id"] = id }
            envelope.merge(failure?.approvalFields ?? [:]) { _, new in new }
            return (try? JSONSerialization.data(withJSONObject: envelope, options: [.withoutEscapingSlashes])) ?? Data()
        }
    }
    /// How an approval sheet ended. Only a click on a button is an answer; AkiTTY's own dismissals end it as `.abort`.
    enum Answer: Equatable {
        case allow, alwaysAllow, deny, expired, unanswered
        var allows: Bool { self == .allow || self == .alwaysAllow }
    }
    // The injected monotonic clock lets tests cross the deadline without racing AppKit's timer.
    static func present(_ alert: NSAlert, in window: NSWindow, timeout: TimeInterval = 120, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, valid: @escaping () -> Bool = { true }) async -> Bool {
        await answer(alert, in: window, timeout: timeout, now: now, valid: valid) == .allow
    }
    static func answer(_ alert: NSAlert, in window: NSWindow, timeout: TimeInterval = 120, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       deadline absoluteDeadline: ReviewDeadline? = nil, raisesSheet: Bool = false, showsCountdown: Bool = false,
                       valid: @escaping () -> Bool = { true }) async -> Answer {
        let deadline = absoluteDeadline ?? ReviewDeadline(uptime: now() + timeout, workspace: nil)
        let remaining = { deadline.remaining(at: now()) }
        guard remaining() > 0 else { return .expired }
        let hasAlwaysAllow = alert.buttons.count == 3 && alert.buttons[1].identifier == alwaysAllowButton
        let denyButton = alert.buttons[hasAlwaysAllow ? 2 : 1]
        let countdown = showsCountdown ? NSTextField(labelWithString: "") : nil
        let updateCountdown = {
            guard let countdown else { return }
            let text = "Time to respond: \(Int(remaining().rounded(.up))) s"
            if countdown.stringValue != text { countdown.stringValue = text }
        }
        if let countdown {
            countdown.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            countdown.textColor = .secondaryLabelColor
            (alert.accessoryView as? NSTextField)?.preferredMaxLayoutWidth = 480
            let contents = [alert.accessoryView, countdown].compactMap { $0 }
            let stack = NSStackView(views: contents); stack.orientation = .vertical; stack.alignment = .leading
            updateCountdown()
            stack.setFrameSize(stack.fittingSize)
            alert.accessoryView = stack
        }
        return await withCheckedContinuation { continuation in
            // AppKit can leave a sheet attached to a closed window without calling its completion handler.
            let once = ResumeOnce(continuation)
            let notifications = NotificationCenter.default
            var closeObserver: (any NSObjectProtocol)?
            var timers: [Timer] = []
            let finish: (Answer) -> Void = { answer in
                if let observer = closeObserver { notifications.removeObserver(observer); closeObserver = nil }
                timers.forEach { $0.invalidate() }; timers.removeAll()
                once.resume(remaining() > 0 ? answer : .expired)
            }
            let dismiss: (Answer) -> Void = { [weak window, weak alert] reason in
                finish(reason)
                if let window, let alert, window.attachedSheet === alert.window {
                    window.endSheet(alert.window, returnCode: .abort)
                }
            }
            closeObserver = notifications.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { dismiss(.unanswered) }
            }
            timers.append(Timer(timeInterval: remaining(), repeats: false) { _ in
                MainActor.assumeIsolated { dismiss(.expired) }
            })
            timers.append(Timer(timeInterval: 0.25, repeats: true) { [weak window, weak alert] _ in
                MainActor.assumeIsolated {
                    guard let alert, let window, window.attachedSheet === alert.window else { finish(.unanswered); return }
                    if remaining() <= 0 { dismiss(.expired) }
                    else if !valid() { dismiss(.unanswered) }
                    else { updateCountdown() }
                }
            })
            alert.beginSheetModal(for: window) { code in
                // A click after the deadline, or once its caller or pane is gone, reaches no one: it is not an answer.
                guard remaining() > 0 else { finish(.expired); return }
                guard valid() else { finish(.unanswered); return }
                switch code {
                case .alertFirstButtonReturn: finish(.allow)
                case .alertSecondButtonReturn: finish(hasAlwaysAllow ? .alwaysAllow : .deny)
                case .alertThirdButtonReturn where hasAlwaysAllow: finish(.deny)
                default: finish(.unanswered)
                }
            }
            alert.window.makeFirstResponder(denyButton)
            if raisesSheet, window.attachedSheet === alert.window { alert.window.makeKeyAndOrderFront(nil) }
            for timer in timers where timer.isValid { RunLoop.main.add(timer, forMode: .common) }
        }
    }
    func showTimeline() {
        collectAll(drain: true)
        do {
            let data = try store.export()
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 820, height: 460)); text.isEditable = false; text.isSelectable = true
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            let formatter = DateFormatter(); formatter.dateStyle = .short; formatter.timeStyle = .medium
            let entries = data.split(separator: 10).map { line -> String in
                guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let event = record["event"] as? String, let source = record["provenance"] as? String else { return "Unreadable local record — evidence is incomplete." }
                let time = (record["time_ms"] as? Double).map { formatter.string(from: Date(timeIntervalSince1970: $0 / 1000)) } ?? "Unknown time"
                let provenance = source == "host" ? "Host record" : source == "shell_untrusted" ? "Shell report (unverified)" : "Program report (unverified)"
                var details: [String] = []
                if let fields = record["fields"] as? [String: Any] {
                    if let pid = fields["peer_pid"] { details.append("Connection opened by process \(pid)") }
                    if let pane = fields["pane_session_id"] { details.append("Terminal \(pane)") }
                    if let client = fields["trusted_client"] as? String { details.append("Trusted client: \(client)") }
                    if fields["approval"] as? String == "saved_rule" { details.append("Approved by a saved Bash approval") }
                    if let code = fields["error_code"] as? String { details.append(code) }
                    if let hash = fields["command_sha256"] as? String { details.append("Command fingerprint \(hash.prefix(12))") }
                    if let counts = fields["state_counts"] as? [String: Int] {
                        let summary = counts.keys.sorted().map { "\($0) \(counts[$0]!)" }.joined(separator: ", ")
                        details.append(summary.isEmpty ? "No active reports" : "Reported states: \(summary)")
                    }
                    if event == "source_gap" || event == "retention_rotated" || event == "incomplete_record_dropped" { details.append("Some earlier observations are unavailable") }
                }
                let session = String((record["session"] as? String ?? "unknown").prefix(8))
                return "\(time) · \(ProgramStatusRecord.displayText(event.replacingOccurrences(of: "_", with: " ")))\n  \(provenance) · Session \(session)\(details.isEmpty ? "" : " · " + details.joined(separator: " · "))"
            }
            text.string = "Local event timeline. Program and shell observations are unverified. Commands are fingerprinted, not stored here. Earlier records may be missing. This is not a tamper-proof audit.\n\(failure.map { "Recording warning: \($0)\n" } ?? "")\n" + entries.joined(separator: "\n\n")
            text.setAccessibilityLabel("Agent event timeline with event sources and retention warnings")
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 840, height: 480)); scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
            text.frame = NSRect(origin: .zero, size: scroll.contentSize)
            text.isVerticallyResizable = true; text.isHorizontallyResizable = false; text.autoresizingMask = [.width]
            text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = true; scroll.documentView = text
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Agent Event Timeline"; window.contentView = scroll; window.center()
            timeline = NSWindowController(window: window); timeline?.showWindow(nil); window.makeKeyAndOrderFront(nil)
        } catch { NSAlert(error: error).runModal() }
    }
    func exportEvents() {
        collectAll(drain: true)
        let panel = NSSavePanel(); panel.nameFieldStringValue = "akitty-events.jsonl"
        panel.message = "Exports retained local metadata with command hashes. Program and shell reports are unverified; records may have gaps."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try store.export().write(to: url, options: .atomic) } catch { NSAlert(error: error).runModal() }
    }
}

extension AgentRequests {
    /// Active records win over their saved summaries. A caller may reuse an ID in a later launch.
    func historyRows() -> [AgentRequestHistoryRow] {
        let now = ProcessInfo.processInfo.systemUptime
        let panes = reviewPanes().filter { !$0.isShutdown }
        let current = records.values.map { record in
            AgentRequestHistoryRow(record, now: now, canShow: activeSheet(record, panes: panes, now: now) != nil,
                                   canCheck: receiptChannel(record, panes: panes) != nil || sshReceiptChannel(record, panes: panes) != nil,
                                   canCancel: canCancelQueued(record, panes: panes, now: now))
        }.sorted(by: AgentRequestHistoryRow.ordered)
        let saved = archive.saved
        guard !saved.isEmpty else { return current }
        let visible = Set(current.map { $0.key.generation })
        return current + saved.reversed().compactMap { visible.contains($0.generation) ? nil : AgentRequestHistoryRow($0) }
    }

    private func canCancelQueued(_ record: RequestRecord, panes: [TerminalView], now: TimeInterval) -> Bool {
        guard !stopped, enabled, record.localQueue == .waiting, record.state == "queued",
              record.workspaceScope != nil, record.sshReference == nil, record.approval == nil,
              now < record.deadline, record.reviewDeadline.remaining(at: now) >= minimumReviewTime,
              queues[record.paneSession]?.contains(record.id) == true else { return false }
        return panes.contains { terminal in
            terminal.session.id == record.paneSession && !terminal.isShutdown &&
                terminal.session.acceptsLocalAgentRequests && terminal.session.workspace?.host == nil &&
                terminal.session.workspaceApproval != nil && currentAttachment(record.id, terminal)
        }
    }

    /// Review can start between a table refresh and the click. Revalidate and mark
    /// just this generation in one main-actor turn, without touching the pane lease.
    func cancelQueued(for key: AgentRequestHistoryRow.Key) -> Bool {
        guard let record = records[key.id], record.historyKey == key,
              canCancelQueued(record, panes: reviewPanes(), now: ProcessInfo.processInfo.systemUptime) else { return false }
        records[key.id]?.localQueue = .cancelling
        return true
    }

    private func activeSheet(_ record: RequestRecord, panes: [TerminalView], now: TimeInterval) -> Presented? {
        guard let entry = attachedSheet(record, now: now),
              panes.contains(where: { $0 === entry.terminal }) else { return nil }
        return entry
    }

    /// Overview already has the current pane. Avoid enumerating every window
    /// for each visible countdown. History actions also recheck pane membership.
    private func attachedSheet(_ record: RequestRecord, now: TimeInterval) -> Presented? {
        guard !stopped, record.state == "awaiting_approval", record.approval == nil, now < record.deadline,
              let entry = presented[record.id], !entry.local || enabled,
              let window = entry.window, let sheet = entry.sheet, window.attachedSheet === sheet,
              let terminal = entry.terminal, !terminal.isShutdown, terminal.window === window, terminal.session.id == record.paneSession,
              currentAttachment(record.id, terminal) else { return nil }
        return entry
    }

    /// Never fall through to the next request on the pane if the selected sheet has ended.
    func showApproval(for key: AgentRequestHistoryRow.Key) -> Bool {
        guard let record = records[key.id], record.historyKey == key,
              let entry = activeSheet(record, panes: reviewPanes().filter { !$0.isShutdown },
                                      now: ProcessInfo.processInfo.systemUptime) else { return false }
        return reveal(entry)
    }

    private func receiptChannel(_ record: RequestRecord, panes: [TerminalView]) -> WorkspaceApproval? {
        guard !stopped, enabled, !record.decision, record.state == "outcome_unknown",
              let instance = record.workspaceInstance else { return nil }
        return panes.lazy.filter { !$0.isShutdown && $0.session.acceptsLocalAgentRequests }
            .compactMap { $0.session.workspaceApproval }.first { $0.instance == instance }
    }

    private func sshReceiptChannel(_ record: RequestRecord, panes: [TerminalView]) -> SSHWorkspaceReview? {
        guard !stopped, record.state == "outcome_unknown", record.sshReceipt == nil,
              let reference = record.sshReference else { return nil }
        return panes.lazy.filter { !$0.isShutdown }.compactMap(\.sshReview).first { $0.matches(reference) }
    }

    /// Reattachment can give a workspace a different pane ID. Match the daemon's instance,
    /// then ensure the same channel and original record survived the async read.
    func checkWorkspaceReceipt(for key: AgentRequestHistoryRow.Key) async -> Bool {
        if let record = records[key.id], record.historyKey == key, let reference = record.sshReference {
            let expected = record.approvalDecision == "allowed" ? "allow_sent" : "deny_sent"
            guard let review = sshReceiptChannel(record, panes: reviewPanes()),
                  let receipt = try? await review.receipt(reference), receipt == expected || receipt == "cancelled",
                  let current = records[key.id], current.historyKey == key,
                  sshReceiptChannel(current, panes: reviewPanes()) === review else { return false }
            records[key.id]?.sshReceipt = receipt
            if let updated = records[key.id] { archive.record(updated, updateOnly: true) }
            return true
        }
        guard let record = records[key.id], record.historyKey == key,
              let approval = receiptChannel(record, panes: source().filter { !$0.isShutdown }),
              (try? await approval.receipt(id: key.id)) == "dispatched",
              let current = records[key.id], current.historyKey == key,
              receiptChannel(current, panes: source().filter { !$0.isShutdown }) === approval else { return false }
        records[key.id]?.observedWorkspaceReceipt = true
        if let updated = records[key.id] { archive.record(updated, updateOnly: true) }
        return true
    }
}

/// Resumes a checked continuation at most once; later calls are ignored. Main-thread only.
private final class ResumeOnce<Value>: @unchecked Sendable {
    private var continuation: CheckedContinuation<Value, Never>?
    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }
    func resume(_ value: Value) {
        continuation?.resume(returning: value); continuation = nil
    }
}
