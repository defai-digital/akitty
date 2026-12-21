import AgentIPC
import Darwin
import Foundation

/// A direct, attachment-scoped channel to the local daemon. The agent socket
/// never carries the bind secret, control tickets or raw terminal operations.
final class WorkspaceApproval: @unchecked Sendable {
    struct Opened: Decodable {
        let pane: UInt32?
        let instance, attachment, secret: String

        var valid: Bool {
            [instance, attachment, secret].allSatisfy(WorkspaceTarget.validID)
        }
    }
    private struct Bound: Decodable {
        let tty_device, audit_seq: UInt64
    }
    struct Review: Decodable, Sendable {
        let request_id: String
        let ticket: String
        let cwd, directory: String
    }
    private struct ResultRecord: Decodable {
        let request_id, state: String
        let receipt: AgentDispatch?
    }
    struct Scope {
        let generation: UUID
        let deadline: UInt64
    }
    private struct Rejected: LocalizedError {
        let message: String
        let code: String?
        var errorDescription: String? { message }
    }
    let instance, attachment: String
    let device, initialAuditSequence: UInt64
    private let data, control: WorkspaceConnection
    private let queue = DispatchQueue(label: "com.defai.akitty.workspace-control", qos: .userInitiated)
    private let state = NSLock()
    private var generation = UUID()
    private var reclaiming = false
    private var retired = false
    private let heartbeat: DispatchSourceTimer

    private init(data: WorkspaceConnection, control: WorkspaceConnection, opened: Opened, bound: Bound) {
        self.data = data
        self.control = control
        instance = opened.instance
        attachment = opened.attachment
        device = bound.tty_device
        initialAuditSequence = bound.audit_seq
        // The daemon expires idle connections, including a control channel on
        // which nobody has requested input. Keep just one heartbeat in flight.
        heartbeat = DispatchSource.makeTimerSource(queue: queue)
        heartbeat.schedule(deadline: .now() + 15, repeating: 15)
        heartbeat.setEventHandler { [weak self] in
            guard let self else { return }
            do { _ = try self.exchange(["op": "check"]) }
            catch { self.disconnect() }
        }
        heartbeat.resume()
    }

    deinit { disconnect() }

    static func open(_ target: WorkspaceTarget, instance: String?, allowRequests: Bool,
                     preferences: TerminalPreferences, directory: String?, helper: URL? = nil,
                     environment: [String: String] = ProcessInfo.processInfo.environment,
                     layouts: Bool = false, workspaceID: String? = nil, requireID: Bool = false,
                     starter: WorkspaceStarter? = nil, supportsStacks: Bool = false,
                     paneLimit: Int = WorkspaceLayout.limit,
                     onConnect: ((WorkspaceConnection) throws -> Void)? = nil) throws -> WorkspaceOpening {
        guard starter == nil || (layouts && requireID && instance == nil && workspaceID == nil && allowRequests) else {
            throw WorkspaceClient.UnsupportedStarter.layout
        }
        guard target.host == nil, WorkspaceTarget.validName(target.name),
              let binary = helper ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("akitty-workspace"),
              let path = WorkspaceConnection.localSocketPath(environment: environment) else {
            throw AkittyError.core("Local workspace approval requires the bundled helper on this Mac.")
        }
        let data = try WorkspaceConnection(localSocket: path, helper: binary)
        try onConnect?(data)
        var request: [String: Any] = ["name": target.name]
        if let instance {
            request["op"] = layouts ? "attach_layout" : "attach"
            request["instance"] = instance
            if let workspaceID { request["workspace_id"] = workspaceID }
            if supportsStacks { request["supports_stacks"] = true }
        } else {
            let shell = preferences.shell.isEmpty ? environment["SHELL"] ?? "/bin/zsh" : preferences.shell
            guard allowRequests, preferences.shellIntegration, ["bash", "zsh"].contains((shell as NSString).lastPathComponent) else {
                throw AkittyError.core("Enable shell integration and choose bash or zsh in Settings → Sessions to use workspace approvals.")
            }
            request["op"] = layouts ? "create_layout" : "create"
            request["shell"] = shell
            request["scrollback"] = preferences.scrollback
            request["folder_history"] = preferences.folderHistory
            if let directory { request["cwd"] = directory }
            if let starter {
                return try WorkspaceAttachment.start(starter, target: target, data: data, settings: request,
                                                     reviewed: true, supportsStacks: supportsStacks, paneLimit: paneLimit)
            }
        }
        let response = try CoreBridge.payload(data.localRequest(request))
        if layouts {
            return try WorkspaceAttachment.open(target, data: data, response: response, local: true,
                                                instance: instance, allowRequests: allowRequests,
                                                workspaceID: workspaceID, requireID: requireID, supportsStacks: supportsStacks,
                                                paneLimit: paneLimit)
        }
        let opened = try JSONDecoder().decode(Opened.self, from: response)
        guard instance == nil || instance == opened.instance, opened.valid else {
            throw AkittyError.core("Invalid workspace identity. List workspaces again.")
        }
        let approval = allowRequests ? try bind(target, data: data, opened: opened) : nil
        return WorkspaceOpening(single: TerminalSession(workspace: target, connection: data, approval: approval))
    }

    static func bind(_ target: WorkspaceTarget, data: WorkspaceConnection, opened: Opened) throws -> WorkspaceApproval {
        guard target.host == nil, opened.valid else { throw AkittyError.core("Invalid local workspace binding.") }
        let control = try data.openSibling()
        let reply = try control.localRequest(["op": "bind", "name": target.name, "instance": opened.instance,
                                              "attachment": opened.attachment, "secret": opened.secret])
        let bound = try JSONDecoder().decode(Bound.self, from: CoreBridge.payload(reply))
        guard bound.tty_device > 0, bound.tty_device < UInt32.max else { throw AkittyError.core("Workspace terminal device unavailable.") }
        return WorkspaceApproval(data: data, control: control, opened: opened, bound: bound)
    }

    var connected: Bool { data.isConnected && control.isConnected }

    /// Retiring one pane is intentional. A concurrent heartbeat failure on
    /// that control channel must leave the shared data connection intact.
    func retire() {
        state.withLock { retired = true; generation = UUID() }
        heartbeat.cancel()
        control.disconnect()
    }

    func disconnect() {
        if !state.withLock({ retired }) { data.disconnect() }
        retire()
    }

    func scope(timeout: TimeInterval) -> Scope {
        let duration = UInt64(min(120, max(0, timeout)) * 1_000_000_000)
        return Scope(generation: state.withLock { generation }, deadline: clock_gettime_nsec_np(CLOCK_MONOTONIC) + duration)
    }

    enum ScopeState { case current, expired, invalidated }

    func status(of scope: Scope) -> ScopeState {
        guard state.withLock({ generation == scope.generation && !reclaiming }), connected else { return .invalidated }
        return clock_gettime_nsec_np(CLOCK_MONOTONIC) < scope.deadline ? .current : .expired
    }

    struct Expired: Error {}

    // The control queue may resume after a valid review has timed out.
    // Report this only before sending a request. A missing reply stays unknown.
    func check(_ scope: Scope) throws {
        switch status(of: scope) {
        case .current: return
        case .expired: throw Expired()
        case .invalidated: throw CancellationError()
        }
    }

    /// A valid daemon refusal means no dispatch. A broken or unrecognizable
    /// reply after sending Allow leaves the outcome unknown.
    private func exchange(_ request: [String: Any]) throws -> Data {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            guard connected else { throw AkittyError.core("Workspace detached. Attach again.") }
            let response = try control.localRequest(request)
            if let envelope = try JSONSerialization.jsonObject(with: response) as? [String: Any],
               envelope["version"] as? Int == 1, envelope["ok"] as? Bool == false, let message = envelope["error"] as? String {
                throw Rejected(message: message, code: envelope["error_code"] as? String)
            }
            return try CoreBridge.payload(response)
        } catch let refusal as Rejected { throw refusal }
        catch {
            // Losing either channel ends this attachment. In particular a lost
            // Review response might have acquired a lease without a ticket.
            disconnect()
            throw error
        }
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    func begin(id: String, command: String, peer: LocalPeer, scope: Scope) async throws -> Review {
        try await perform { [self] in
            guard peer.connected else { throw CancellationError() }
            try check(scope)
            let data: Data
            do {
                data = try exchange(["op": "review", "command": command, "request_id": id,
                                     "pid": peer.pid, "deadline_ns": scope.deadline])
            } catch let refusal as Rejected where refusal.code == "shell_not_ready" {
                throw AgentCommandHost.ShellNotReady()
            }
            guard let review = try? JSONDecoder().decode(Review.self, from: data),
                  review.request_id == id, review.ticket.utf8.count == 64, review.ticket.allSatisfy(\.isHexDigit) else {
                disconnect()
                throw AkittyError.core("Invalid workspace approval ticket.")
            }
            return review
        }
    }

    func cancel(_ review: Review, denied: Bool) async throws {
        try await perform { [self] in
            _ = try exchange(["op": "decide", "request_id": review.request_id,
                              "ticket": review.ticket, "decision": denied ? "deny" : "cancel"])
        }
    }

    func dispatch(_ review: Review, peer: LocalPeer, scope: Scope) async throws -> AgentDispatch {
        try await perform { [self] in
            guard peer.connected else { throw CancellationError() }
            try check(scope)
            do {
                let data = try exchange(["op": "decide", "request_id": review.request_id,
                                         "ticket": review.ticket, "decision": "allow"])
                let record = try JSONDecoder().decode(ResultRecord.self, from: data)
                guard record.request_id == review.request_id, record.state == "dispatched",
                      let receipt = record.receipt, receipt.accepted, receipt.completion_untrusted else {
                    throw AkittyError.core("Invalid workspace dispatch receipt.")
                }
                return receipt
            } catch let refusal as Rejected { throw refusal }
            catch {
                disconnect()
                throw AgentCommandHost.DispatchUnknown(cause: error)
            }
        }
    }

    func check() async throws {
        struct Check: Decodable { let exited: Bool }
        try await perform { [self] in
            guard try !JSONDecoder().decode(Check.self, from: exchange(["op": "check"])).exited else {
                throw AkittyError.core("Workspace shell has exited.")
            }
        }
    }

    func audit(after: UInt64) async throws -> Data {
        try await perform { [self] in try exchange(["op": "audit", "after": after]) }
    }

    func receipt(id: String) async throws -> String {
        try await perform { [self] in
            let data = try exchange(["op": "receipt", "request_id": id])
            let receipt = try JSONDecoder().decode(ResultRecord.self, from: data)
            guard receipt.request_id == id else { throw AkittyError.core("Invalid workspace receipt.") }
            return receipt.state
        }
    }

    /// Invalidate queued approvals immediately on the UI thread. Reclaim
    /// never waits behind a render, image transfer or the terminal input queue.
    func reclaim(completion: @escaping @MainActor @Sendable (Error?) -> Void) {
        let start = state.withLock {
            generation = UUID()
            if reclaiming { return false }
            reclaiming = true
            return true
        }
        guard start else { return }
        queue.async { [self] in
            var failure: Error?
            do { _ = try exchange(["op": "reclaim"]) }
            catch { failure = error; disconnect() }
            state.withLock { reclaiming = false }
            DispatchQueue.main.async { [failure] in completion(failure) }
        }
    }
}
