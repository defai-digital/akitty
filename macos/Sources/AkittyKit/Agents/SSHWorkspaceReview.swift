import Foundation

/// The writer may prepare an offer. Only its sibling carries permission replies.
/// Tests substitute the transport, never the SSH executable or arguments.
protocol SSHReviewTransport: AnyObject, Sendable {
    var sshHost: String? { get }
    var isConnected: Bool { get }
    func preparePermissionReview(pane: UInt32) throws -> Data
    func openSSHControl() throws -> any SSHReviewTransport
    func permissionRequest(_ request: [String: Any]) throws -> Data
    func disconnect()
}

extension WorkspaceConnection: SSHReviewTransport {
    func openSSHControl() throws -> any SSHReviewTransport {
        guard sshHost != nil else { throw AkittyError.core("SSH permission reviews require an SSH transport.") }
        return try openSibling()
    }
}

/// An opaque reference to a single answer. History keeps no binding key, command or live channel.
struct SSHReviewReference: Equatable {
    let target: WorkspaceTarget
    let pane: UInt32
    let instance: String
    let ticket: String
}

private enum SSHReplyFailure: Error { case rejected, invalid }

private struct SSHReply<Content: Decodable>: Decodable {
    let version: Int
    let ok: Bool
    let data: Content?

    static func read(_ bytes: Data) throws -> Content {
        guard bytes.count <= 32_768, let reply = try? JSONDecoder().decode(Self.self, from: bytes),
              reply.version == 1 else { throw SSHReplyFailure.invalid }
        guard reply.ok else { throw SSHReplyFailure.rejected }
        guard let content = reply.data else { throw SSHReplyFailure.invalid }
        return content
    }
}

private func validReviewID(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

struct SSHReviewEvent: Decodable {
    struct Review: Decodable {
        let agent, command: String
        let cwd, reason: String?
    }
    let ticket: String
    let pid: Int32
    let remaining_ms: Int
    let review: Review

    @MainActor func validated() throws -> AgentRequests.PermissionRequest {
        guard validReviewID(ticket), pid > 0, (1...45_000).contains(remaining_ms),
              ["claude-code", "codex"].contains(review.agent),
              review.cwd.map({ $0.hasPrefix("/") && $0.utf8.count <= 512 }) ?? true,
              (review.reason?.utf8.count ?? 0) <= 1024 else {
            throw AkittyError.core("Invalid SSH permission request.")
        }
        try AgentRequests.validateDecisionCommand(review.command)
        return .init(agent: review.agent, tool: "Bash", command: review.command, cwd: review.cwd, reason: review.reason)
    }
}

@MainActor final class SSHPermission {
    enum Delivery { case sent, cancelled, unknown }
    let reference: SSHReviewReference
    let deadline: TimeInterval
    let request: AgentRequests.PermissionRequest
    let eventSession: String
    let reportedPID: Int32
    private weak var channel: SSHWorkspaceReview?
    private(set) var attempted = false
    private(set) var delivery: Delivery?

    fileprivate init(_ event: SSHReviewEvent, reference: SSHReviewReference, channel: SSHWorkspaceReview) throws {
        request = try event.validated()
        self.reference = reference
        deadline = ProcessInfo.processInfo.systemUptime + Double(event.remaining_ms) / 1000
        self.channel = channel
        eventSession = channel.eventSession
        reportedPID = event.pid
    }

    var valid: Bool {
        !attempted && channel?.current === self && channel?.connected == true && ProcessInfo.processInfo.systemUptime < deadline
    }

    func matches(_ other: AgentRequests.PermissionRequest) -> Bool {
        // Swift string equality folds distinct Unicode byte sequences.
        func exact(_ a: String?, _ b: String?) -> Bool {
            if let a, let b { return a.utf8.elementsEqual(b.utf8) }
            return a == nil && b == nil
        }
        return !other.canRemember && request.agent == other.agent && other.tool == "Bash"
            && exact(request.command, other.command) && exact(request.cwd, other.cwd) && exact(request.reason, other.reason)
    }

    func answer(_ allow: Bool) async throws -> Delivery {
        guard valid, let channel else { throw CancellationError() }
        attempted = true
        let result = try await channel.answer(reference, allow: allow)
        delivery = result
        return result
    }
}

/// One opt-in, one SSH pane and one attachment. Closing the control channel
/// withdraws a pending review without ending the shared terminal connection.
@MainActor final class SSHWorkspaceReview {
    private struct Offer: Decodable { let key, instance, attachment: String }
    private struct Identity: Decodable { let instance, attachment: String }
    private struct Next: Decodable { let request: SSHReviewEvent? }
    private struct Check: Decodable { let current: Bool }
    private struct Receipt: Decodable { let receipt: String }
    private struct Empty: Decodable {}

    private weak var terminal: TerminalView?
    private weak var service: AgentRequests?
    private let target: WorkspaceTarget
    private let pane: UInt32
    private let io = DispatchQueue(label: "com.defai.akitty.ssh-permission", qos: .userInitiated)
    private var control: (any SSHReviewTransport)?
    private var instance: String?
    private var task: Task<Void, Never>?
    private(set) var current: SSHPermission?
    fileprivate let eventSession = UUID().uuidString

    private init(_ terminal: TerminalView, target: WorkspaceTarget, pane: UInt32, service: AgentRequests) {
        self.terminal = terminal
        self.target = target
        self.pane = pane
        self.service = service
    }

    private var attached: Bool {
        guard let terminal, terminal.sshReview === self, !terminal.isShutdown, terminal.window != nil,
              !terminal.session.workspaceDisconnected, terminal.snapshot?.exited != true else { return false }
        return terminal.session.workspace == target && terminal.session.workspacePane?.id == pane
    }

    var connected: Bool { attached && instance != nil && control?.isConnected == true }

    static func start(in terminal: TerminalView, service: AgentRequests, writer: any SSHReviewTransport) throws {
        guard terminal.sshReview == nil, !terminal.isShutdown, terminal.window != nil, terminal.snapshot?.exited != true,
              let target = terminal.session.workspace, let host = target.host, host == writer.sshHost,
              let pane = terminal.session.workspacePane?.id, writer.isConnected, !terminal.session.workspaceDisconnected else {
            throw AkittyError.core("Select a connected SSH workspace pane first.")
        }
        let review = SSHWorkspaceReview(terminal, target: target, pane: pane, service: service)
        terminal.sshReview = review
        review.task = Task { [weak review, weak terminal] in
            do {
                try await review?.connect(writer)
                while !Task.isCancelled, let review, review.connected {
                    try await review.receive()
                }
                review?.stop()
            } catch {
                guard let review, review.attached, !Task.isCancelled else { review?.stop(); return }
                let started = review.instance != nil
                review.stop()
                terminal?.show(AkittyError.core(started
                    ? "SSH permission review stopped. Check Request History before retrying anything."
                    : "Cannot start SSH permission review. Check the SSH connection and running Linux helper. An older daemon may still be running after an update."))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        current = nil
        control?.disconnect()
        control = nil
        if terminal?.sshReview === self { terminal?.sshReview = nil }
    }

    /// Keep long polls off Swift's cooperative pool. All control exchanges
    /// are serialized, including human answers, liveness and receipt queries.
    private func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private func connect(_ writer: any SSHReviewTransport) async throws {
        guard attached else { throw CancellationError() }
        let pane = pane, name = target.name
        let offer = try await background { try SSHReply<Offer>.read(writer.preparePermissionReview(pane: pane)) }
        guard attached, validReviewID(offer.key), validReviewID(offer.attachment), validReviewID(offer.instance) else {
            throw AkittyError.core("Invalid SSH workspace review offer.")
        }
        let link = try await background { try writer.openSSHControl() }
        guard link !== writer, link.sshHost == target.host, attached else {
            if link !== writer { link.disconnect() }
            throw AkittyError.core("SSH workspace review connection changed.")
        }
        control = link
        let identity: Identity = try await exchange(["op": "bind", "name": name, "pane": pane, "key": offer.key])
        guard attached, identity.instance == offer.instance, identity.attachment == offer.attachment else {
            throw AkittyError.core("The SSH review connection belongs to a different attachment.")
        }
        instance = identity.instance
    }

    private func exchange<T: Decodable & Sendable>(_ message: [String: Any]) async throws -> T {
        guard let control, attached else { throw CancellationError() }
        return try await background { try SSHReply<T>.read(control.permissionRequest(message)) }
    }

    private func receive() async throws {
        let next: Next = try await exchange(["op": "next"])
        guard connected, let instance, let terminal, let service else { throw CancellationError() }
        guard let event = next.request else {
            // A helper that returns immediately must not cause an unbounded loop.
            try await Task.sleep(nanoseconds: 100_000_000)
            return
        }
        let reference = SSHReviewReference(target: target, pane: pane, instance: instance, ticket: event.ticket)
        let permission = try SSHPermission(event, reference: reference, channel: self)
        current = permission
        let monitor = Task { [weak self] in
            while !Task.isCancelled, permission.valid {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self, permission.valid else { return }
                    let check: Check = try await self.exchange(["op": "check", "ticket": reference.ticket])
                    if !check.current, self.current === permission, !permission.attempted { self.current = nil }
                } catch {
                    if !Task.isCancelled { self?.stop() }
                    return
                }
            }
        }
        defer { monitor.cancel(); current = nil }
        do {
            _ = try await service.decide(permission.request, in: terminal, origin: .ssh(permission))
        } catch {
            if permission.attempted {
                // A framed rejection leaves the channel usable. A transport
                // failure requires a fresh, explicitly enabled connection.
                if permission.delivery == nil { throw error }
                return
            }
            if connected, current === permission, ProcessInfo.processInfo.systemUptime < permission.deadline {
                // No answer was sent. Let the agent handle its own prompt.
                let _: Empty = try await exchange(["op": "cancel", "ticket": reference.ticket])
            }
        }
    }

    fileprivate func answer(_ reference: SSHReviewReference, allow: Bool) async throws -> SSHPermission.Delivery {
        let reply: Receipt
        do { reply = try await exchange(["op": "decide", "ticket": reference.ticket, "allow": allow]) }
        catch SSHReplyFailure.rejected { return .cancelled }
        if reply.receipt == (allow ? "allow_sent" : "deny_sent") { return .sent }
        if reply.receipt == "cancelled" { return .cancelled }
        if reply.receipt == "unknown" { return .unknown }
        throw SSHReplyFailure.invalid
    }

    func matches(_ reference: SSHReviewReference) -> Bool {
        connected && reference.target == target && reference.pane == pane && reference.instance == instance
    }

    func receipt(_ reference: SSHReviewReference) async throws -> String {
        guard matches(reference) else { throw CancellationError() }
        let response: Receipt = try await exchange(["op": "receipt", "ticket": reference.ticket])
        return response.receipt
    }
}
