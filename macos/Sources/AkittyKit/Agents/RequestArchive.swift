import Foundation

/// Only the caller's bounded request ID can contribute text. Everything else is a
/// host-generated value or a closed enum. This type carries no authority or live pane ID.
struct RequestSummary: Codable, Equatable, Sendable {
    enum Target: String, Codable { case terminal, workspace, ssh }
    enum Method: String, Codable { case human, savedRule = "saved_rule", trusted }
    enum Answer: String, Codable { case allowed, denied }
    enum Outcome: String, Codable {
        case dispatched, allowed, denied, expired, cancelled, failed
        case unknown = "outcome_unknown", receipt, answerSent, withdrawn
    }

    let id: String
    let generation: UUID
    let receivedMS: Int64
    let target: Target
    let permission: Bool
    let outcome: Outcome
    let method: Method?
    let answer: Answer?

    init?(_ record: AgentRequests.RequestRecord) {
        guard let final = Outcome(rawValue: record.state) else { return nil }
        id = record.id
        generation = record.generation
        receivedMS = Int64(record.received.timeIntervalSince1970 * 1000)
        target = record.sshReference != nil ? .ssh : record.workspaceName == nil ? .terminal : .workspace
        permission = record.decision
        method = record.approval.flatMap(Method.init(rawValue:))
        answer = record.approvalDecision.flatMap(Answer.init(rawValue:))
        if final == .unknown, let receipt = record.sshReceipt {
            outcome = receipt == "cancelled" ? .withdrawn : .answerSent
        } else if final == .unknown && record.observedWorkspaceReceipt {
            outcome = .receipt
        } else { outcome = final }
        guard valid else { return nil }
    }

    var valid: Bool {
        guard AgentRequests.isValidRequestID(id), (0...253_402_300_799_999).contains(receivedMS),
              target != .ssh || permission else { return false }
        switch outcome {
        case .dispatched: return !permission
        case .allowed: return permission
        case .receipt: return !permission && target == .workspace
        case .answerSent, .withdrawn: return target == .ssh
        default: return true
        }
    }
}

/// The lock protects the in-memory view and enqueue order only. A single worker
/// loads and encodes snapshots off the main actor. It never waits on AppKit.
final class RequestArchive: @unchecked Sendable {
    static let limit = 1024
    static let byteLimit = 512 * 1024
    /// Completed summaries expire this long after the request was received.
    static let retentionDays = 30
    private static let retentionMS = Int64(retentionDays) * 86_400_000
    private static let clockSkewMS: Int64 = 5 * 60 * 1000
    enum Status: Equatable { case idle, loading, off, enabling, deleting, on, failed(String) }
    private struct Snapshot: Codable {
        let version: Int
        let entries: [RequestSummary]
    }

    private let store: AgentEventStore
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "com.defai.akitty.request-summaries", qos: .utility)
    private let clock: @Sendable () -> Date
    private var nextExpiry = Int64.max
    private var state: Status = .idle
    private var entries: [RequestSummary] = []
    private var scheduled = false

    init(store: AgentEventStore, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.clock = clock
    }
    var status: Status { lock.withLock { state } }
    var saved: [RequestSummary] {
        lock.withLock {
            guard state == .on else { return [] }
            if pruneLocked(atMS: nowMS) { scheduleLocked() }
            return entries
        }
    }

    func start(retry: Bool = false) {
        lock.withLock {
            switch state {
            case .idle: break
            case .failed where retry: break
            default: return
            }
            state = .loading
            worker.async {
                do {
                    guard let data = try self.store.readRequestSummaries() else {
                        self.lock.withLock { self.entries.removeAll(); self.state = .off }
                        return
                    }
                    let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
                    guard snapshot.version == 1, snapshot.entries.count <= Self.limit,
                          snapshot.entries.allSatisfy(\.valid),
                          Set(snapshot.entries.map(\.generation)).count == snapshot.entries.count else {
                        throw AkittyError.core("Invalid saved request summaries.")
                    }
                    self.activate(previous: snapshot.entries)
                } catch { self.fail(error) }
            }
        }
    }

    private func activate(previous: [RequestSummary]) {
        let changed = lock.withLock {
            // Include requests finished after confirmation, even during the initial file write.
            let now = nowMS
            let kept = (previous + entries).filter { isRetained($0.receivedMS, atMS: now) }
            entries = Array(kept.suffix(Self.limit))
            updateExpiryLocked()
            let changed = entries != previous
            scheduled = changed
            state = .on
            return changed
        }
        if changed { persist() }
    }

    /// Only the native history window changes this setting. Enabling starts empty.
    func setSaving(_ enabled: Bool) {
        lock.withLock {
            switch (state, enabled) {
            case (.off, true), (.on, false), (.failed, false): break
            default: return
            }
            state = enabled ? .enabling : .deleting
            entries.removeAll()
            nextExpiry = .max
            worker.async {
                do {
                    if enabled {
                        let data = try JSONEncoder().encode(Snapshot(version: 1, entries: []))
                        try self.store.writeRequestSummaries(data, creating: true)
                        self.activate(previous: [])
                    } else {
                        try self.store.deleteRequestSummaries()
                        self.lock.withLock { self.state = .off }
                    }
                } catch { self.fail(error) }
            }
        }
    }

    func record(_ record: AgentRequests.RequestRecord, updateOnly: Bool = false) {
        lock.withLock {
            guard state == .on || state == .loading || state == .enabling, let summary = RequestSummary(record) else { return }
            let now = nowMS
            var changed = pruneLocked(atMS: now)
            defer { if changed { scheduleLocked() } }
            // Expired requests stay gone, even if a receipt arrived late.
            guard isRetained(summary.receivedMS, atMS: now) else { return }
            if let index = entries.lastIndex(where: { $0.generation == summary.generation }) {
                if entries[index] == summary { return }
                entries[index] = summary
            } else {
                // A later receipt must not import a request that predates consent or was evicted.
                guard !updateOnly else { return }
                if entries.count == Self.limit { entries.removeFirst() }
                entries.append(summary)
            }
            nextExpiry = min(nextExpiry, summary.receivedMS + Self.retentionMS)
            changed = true
        }
    }

    private var nowMS: Int64 { Int64(clock().timeIntervalSince1970 * 1000) }
    /// The window expires at the cutoff; dates beyond a small clock skew are
    /// implausible and dropped instead of surviving until the clock catches up.
    private func isRetained(_ receivedMS: Int64, atMS nowMS: Int64) -> Bool {
        receivedMS > nowMS - Self.retentionMS && receivedMS <= nowMS + Self.clockSkewMS
    }
    private func updateExpiryLocked() {
        nextExpiry = entries.lazy.map(\.receivedMS).min().map { $0 + Self.retentionMS } ?? .max
    }
    @discardableResult
    private func pruneLocked(atMS nowMS: Int64) -> Bool {
        guard nowMS >= nextExpiry else { return false }
        let count = entries.count
        entries.removeAll { !isRetained($0.receivedMS, atMS: nowMS) }
        updateExpiryLocked()
        return count != entries.count
    }
    private func scheduleLocked() {
        guard state == .on, !scheduled else { return }
        scheduled = true
        worker.async { self.persist() }
    }

    private func persist() {
        let snapshot: Snapshot? = lock.withLock {
            scheduled = false
            guard state == .on else { return nil }
            // Any snapshot, coalesced or not, writes the pruned view.
            pruneLocked(atMS: nowMS)
            return Snapshot(version: 1, entries: entries)
        }
        guard let snapshot else { return }
        do { try store.writeRequestSummaries(JSONEncoder().encode(snapshot), creating: false) }
        catch { fail(error, writing: true) }
    }
    private func fail(_ error: Error, writing: Bool = false) {
        lock.withLock {
            // An explicit delete queued behind a failed write owns the next status.
            if writing && state == .deleting { return }
            entries.removeAll()
            nextExpiry = .max
            state = .failed(error.localizedDescription)
        }
    }
    /// Use the recorder's existing tick so a quiet, open app also expires
    /// saved records without a second timer or a scan on every refresh.
    func expireDueSummaries() {
        lock.withLock {
            guard state == .on, nextExpiry != .max else { return }
            if pruneLocked(atMS: nowMS) { scheduleLocked() }
        }
    }
    /// Drain earlier snapshots at ordinary termination, never on a request's response path.
    func flush() {
        expireDueSummaries()
        worker.sync {}
    }
}
