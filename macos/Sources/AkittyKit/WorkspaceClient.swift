import Darwin
import Foundation

extension WorkspaceConnection.Features {
    var limits: (panes: Int, account: Int)? {
        let layouts = workspace_layouts == true
        let group = pane_limit ?? (layouts ? WorkspaceLayout.limit : 1)
        let account = pty_limit ?? 32
        guard (1...WorkspaceLayout.limit).contains(group), (1...32).contains(account),
              workspace_ids != true || (layouts && pane_limit != nil && pty_limit != nil) else { return nil }
        return (layouts ? min(group, account) : 1, account)
    }
}

struct WorkspaceCatalog: Sendable {
    let entries: [WorkspaceListing]
    let capacity: String

    /// The caller has confirmed the original host. A name may have been
    /// reused since the screen froze. Never suggest an unrelated entry.
    func originalWorkspace(named name: String, id: String) throws -> WorkspaceListing {
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw AkittyError.core("The original workspace “\(name)” is no longer listed. The last screen is still available.")
        }
        guard let found = entry.workspace_id else {
            throw AkittyError.core("This helper cannot verify the original workspace. Use Shell → Attach Workspace… to choose by name.")
        }
        guard found == id else {
            throw AkittyError.core("A different workspace now uses the name “\(name)”. The last screen is still available. Use Shell → Attach Workspace… to choose another workspace.")
        }
        guard entry.unavailable != true else {
            throw AkittyError.core("The original workspace “\(name)” is currently unavailable. The last screen is still available.")
        }
        return entry
    }

    init(entries: [WorkspaceListing], features: WorkspaceConnection.Features, remote: Bool) throws {
        let identified = features.workspace_ids == true
        guard let limits = features.limits,
              entries.count <= limits.account, Set(entries.map(\.name)).count == entries.count,
              Set(entries.compactMap(\.workspace_id)).count == (identified ? entries.count : 0),
              entries.allSatisfy({ entry in
                  WorkspaceTarget.validName(entry.name) && (1...limits.panes).contains(entry.pane_count ?? 1)
                      && (!identified || entry.pane_count != nil)
                      && (entry.workspace_id.map(WorkspaceTarget.validID) ?? !identified)
                      && (entry.approval_instance.map { !remote && features.local_approval == true && WorkspaceTarget.validID($0) } ?? true)
              }) else { throw AkittyError.core("Invalid workspace list. Check the workspace helper.") }
        let count = entries.reduce(0) { $0 + ($1.pane_count ?? 1) }
        guard count <= limits.account else { throw AkittyError.core("Workspace list exceeds the account limit.") }
        self.entries = entries
        capacity = identified
            ? "\(count) of \(limits.account) pane slots listed on this account. Up to \(limits.panes) per workspace."
            : "Older helper. Terminal-only workspaces are selected by name. Verify the name before attaching."
    }
}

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

        func checkCancellation() throws {
            if lock.withLock({ cancelled }) { throw CancellationError() }
        }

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

    static func validateStartingPath(_ path: String) throws {
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control
                  || $0.properties.isBidiControl || CharacterSet.newlines.contains($0) }) else {
            throw AkittyError.core("Use an absolute starting directory on the workspace host, up to 4,096 UTF-8 bytes without control characters.")
        }
    }

    enum StartingFolderError: LocalizedError {
        case unavailable, file, permission
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The starting folder is unavailable. Check the path and any connected drives."
            case .file: return "The selected item is a file. Choose a starting folder."
            case .permission: return "You don't have permission to enter the starting folder."
            }
        }
    }

    private static func checkLocalFolder(_ path: String) throws {
        var info = stat()
        guard stat(path, &info) == 0 else {
            throw errno == EACCES || errno == EPERM ? StartingFolderError.permission : .unavailable
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw StartingFolderError.file }
        guard access(path, X_OK) == 0 else { throw StartingFolderError.permission }
    }

    private func exchange<T: Sendable>(host: String?, startingPath: String? = nil, existingLocalOnly: Bool = false,
                                       _ work: @escaping @Sendable (WorkspaceConnection, Pending) throws -> T) async throws -> T {
        let pending = Pending()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result {
                            // A mounted volume may be slow. Check off the UI thread
                            // before starting the helper. SSH paths belong to the host.
                            if let startingPath {
                                try Self.validateStartingPath(startingPath)
                                if host == nil { try Self.checkLocalFolder(startingPath) }
                            }
                            try pending.checkCancellation()
                            let connection = try existingLocalOnly
                                ? WorkspaceConnection.existingLocalCatalog(helper: helper, environment: environment)
                                : WorkspaceConnection(host: host, helper: helper, environment: environment)
                            try pending.track(connection)
                            return try work(connection, pending)
                        })
                    }
                }
            } catch let failure as WorkspaceAttachment.StarterFailure {
                // After sending a create, cancellation cannot undo the work
                // or turn a definite refusal into an unknown outcome.
                throw failure
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { pending.cancel() }
    }

    func list(host: String?) async throws -> [WorkspaceListing] {
        try await catalog(host: host).entries
    }

    func catalog(host: String?, existingLocalOnly: Bool = false) async throws -> WorkspaceCatalog {
        guard host == nil || !existingLocalOnly else { throw AkittyError.core("The local workspace list cannot use SSH.") }
        return try await exchange(host: host, existingLocalOnly: existingLocalOnly) { connection, _ in
            let features = try connection.features()
            let entries = try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"], limit: 32_768))
            return try WorkspaceCatalog(entries: entries, features: features, remote: host != nil)
        }
    }

    enum UnsupportedStarter: LocalizedError, Equatable {
        case layout, review, capacity(Int)
        var errorDescription: String? {
            switch self {
            case .layout: return "The running helper cannot create this layout. Choose 1 shell or try again with a compatible helper."
            case let .capacity(limit): return "This helper's pane limit is \(limit) per workspace. Choose a smaller layout."
            case .review: return "The running helper does not support local reviews. Use a compatible helper or turn off review for this workspace."
            }
        }
    }

    func open(_ target: WorkspaceTarget, create: Bool, directory: String?, instance: String?, workspaceID: String? = nil,
              allowRequests: Bool, preferences: TerminalPreferences, starter: WorkspaceStarter? = nil) async throws -> WorkspaceOpening {
        guard starter == nil || (create && target.host == nil && workspaceID == nil && instance == nil) else {
            throw AkittyError.core("Starter layouts are available only when creating a workspace on this Mac.")
        }
        return try await exchange(host: target.host, startingPath: create ? directory : nil) { connection, pending in
            let features = try connection.features()
            let layouts = features.workspace_layouts == true
            let identified = features.workspace_ids == true
            let stacks = layouts && identified && features.workspace_stacks == true
            guard let limits = features.limits else {
                if starter != nil { throw UnsupportedStarter.layout }
                throw AkittyError.core("Invalid pane limits. Check the workspace helper.")
            }
            if let starter {
                guard features.workspace_starters == true, layouts, identified else { throw UnsupportedStarter.layout }
                guard starter.count <= limits.panes else { throw UnsupportedStarter.capacity(limits.panes) }
                if allowRequests && features.local_approval != true { throw UnsupportedStarter.review }
            }
            guard (!identified || layouts),
                  create ? (workspaceID == nil && instance == nil) : (workspaceID != nil) == identified,
                  workspaceID.map(WorkspaceTarget.validID) ?? true,
                  !allowRequests || create || instance != nil else {
                throw AkittyError.core("Workspace identity or helper capabilities changed. List workspaces again.")
            }
            // A review-capable workspace always requires a verified local
            // attachment. Only allowRequests permits binding a control channel.
            if allowRequests || instance != nil {
                guard target.host == nil, features.local_approval == true else {
                    throw AkittyError.core("The running helper predates local approvals. You can still attach to existing workspaces. Finish and end those workspaces before restarting your Mac to load the new helper.")
                }
                return try WorkspaceApproval.open(target, instance: instance, allowRequests: allowRequests,
                                                  preferences: preferences, directory: directory, helper: helper,
                                                  environment: environment ?? ProcessInfo.processInfo.environment, layouts: layouts,
                                                  workspaceID: workspaceID, requireID: identified, starter: starter, supportsStacks: stacks,
                                                  paneLimit: limits.panes, onConnect: pending.track)
            }
            let operation = create ? "create" : "attach"
            var command: [String: Any] = ["op": layouts ? operation + "_layout" : operation, "name": target.name]
            if create {
                if let directory { command["cwd"] = directory }
                if target.host == nil, !preferences.shell.isEmpty { command["shell"] = preferences.shell }
                command["scrollback"] = preferences.scrollback
                if let starter {
                    return try WorkspaceAttachment.start(starter, target: target, data: connection, settings: command,
                                                         reviewed: false, supportsStacks: stacks, paneLimit: limits.panes)
                }
            } else if let workspaceID {
                command["op"] = "attach_listed"
                command["workspace_id"] = workspaceID
                if stacks { command["supports_stacks"] = true }
            }
            let response = try connection.payload(command, limit: 32_768)
            if layouts {
                return try WorkspaceAttachment.open(target, data: connection, response: response,
                                                    workspaceID: workspaceID, requireID: identified, supportsStacks: stacks,
                                                    paneLimit: limits.panes)
            }
            // A new client starts without a snapshot revision and waits for the
            // shell's keyboard and mouse modes before accepting input.
            return WorkspaceOpening(single: TerminalSession(workspace: target, connection: connection))
        }
    }
}
