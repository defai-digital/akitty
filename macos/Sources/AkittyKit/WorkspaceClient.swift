import Foundation

/// Blocking helper and SSH exchanges run off the main actor. Both the menu
/// and the interactive Shortcuts picker negotiate the same capabilities.
struct WorkspaceClient: Sendable {
    let helper: URL?
    let environment: [String: String]?

    init(helper: URL? = nil, environment: [String: String]? = nil) {
        self.helper = helper
        self.environment = environment
    }

    /// Cancellation interrupts just this lookup or attachment, including
    /// the switch from a local relay to the authenticated data channel.
    private final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var connection: WorkspaceConnection?
        private var cancelled = false

        func track(_ channel: WorkspaceConnection) throws {
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                connection = channel
            }
        }

        func cancel() {
            let active = lock.withLock {
                cancelled = true
                return connection
            }
            active?.disconnect()
        }
    }

    private func exchange<T: Sendable>(host: String?, _ work: @escaping @Sendable (WorkspaceConnection, Pending) throws -> T) async throws -> T {
        let pending = Pending()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result {
                            let connection = try WorkspaceConnection(host: host, helper: helper, environment: environment)
                            try pending.track(connection)
                            return try work(connection, pending)
                        })
                    }
                }
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { pending.cancel() }
    }

    func list(host: String?) async throws -> [WorkspaceListing] {
        try await exchange(host: host) { connection, _ in
            try connection.hello()
            let entries = try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"], limit: 32_768))
            guard entries.count <= 32, Set(entries.map(\.name)).count == entries.count,
                  entries.allSatisfy({ WorkspaceTarget.validName($0.name) && (1...WorkspaceLayout.limit).contains($0.pane_count ?? 1) }) else {
                throw AkittyError.core("Invalid workspace list. Check the workspace helper.")
            }
            return entries
        }
    }

    func open(_ target: WorkspaceTarget, create: Bool, directory: String?, instance: String?,
              allowRequests: Bool, preferences: TerminalPreferences) async throws -> WorkspaceOpening {
        try await exchange(host: target.host) { connection, pending in
            let features = try connection.features()
            let layouts = features.workspace_layouts == true
            // A review-capable workspace always requires a verified local
            // attachment. Only allowRequests permits binding a control channel.
            if allowRequests || instance != nil {
                guard target.host == nil, features.local_approval == true else {
                    throw AkittyError.core("The running helper predates local approvals. You can still attach to existing workspaces. Finish and end those workspaces before restarting your Mac to load the new helper.")
                }
                return try WorkspaceApproval.open(target, instance: instance, allowRequests: allowRequests,
                                                  preferences: preferences, directory: directory, helper: helper,
                                                  environment: environment ?? ProcessInfo.processInfo.environment, layouts: layouts,
                                                  onConnect: pending.track)
            }
            let operation = create ? "create" : "attach"
            var command: [String: Any] = ["op": layouts ? operation + "_layout" : operation, "name": target.name]
            if create {
                if let directory { command["cwd"] = directory }
                if target.host == nil, !preferences.shell.isEmpty { command["shell"] = preferences.shell }
                command["scrollback"] = preferences.scrollback
            }
            let response = try connection.payload(command, limit: 32_768)
            if layouts { return try WorkspaceAttachment.open(target, data: connection, response: response) }
            // A new client starts without a snapshot revision and waits for the
            // shell's keyboard and mouse modes before accepting input.
            return WorkspaceOpening(single: TerminalSession(workspace: target, connection: connection))
        }
    }
}
