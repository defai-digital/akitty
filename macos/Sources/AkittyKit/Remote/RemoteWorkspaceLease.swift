import AppKit
import AgentIPC

/// One exclusive writer for a detached workspace. The opening owns every pane,
/// but only the explicitly reviewed subset gets a phone view and a screen reader.
@MainActor final class RemoteWorkspaceLease {
    let target: WorkspaceTarget
    let panes: [TerminalView]
    private var opening: WorkspaceOpening?

    static func eligible(_ entry: WorkspaceListing) -> Bool {
        !entry.attached && !entry.exited && entry.unavailable != true && (entry.pane_count ?? 0) > 0 &&
            entry.workspace_id.map(WorkspaceTarget.validID) == true
    }

    private init(target: WorkspaceTarget, opening: WorkspaceOpening, panes: [TerminalView]) {
        self.target = target
        self.opening = opening
        self.panes = panes
    }

    /// The checklist is based on actual layout IDs, which may have gaps after pane removal.
    /// Never select by ordinal position or use the name as a fallback for an old ID.
    static func acquire(_ entry: WorkspaceListing, host: String?, client: WorkspaceClient,
                        review: (WorkspaceLayout) async throws -> Set<UInt32>) async throws -> RemoteWorkspaceLease {
        guard eligible(entry), let id = entry.workspace_id else {
            throw AkittyError.core("Choose a detached workspace with a current workspace ID.")
        }
        let target = WorkspaceTarget(host: host, name: entry.name)
        let preferences = TerminalPreferences.load()
        let opening = try await client.open(target, create: false, directory: nil, instance: host == nil ? entry.approval_instance : nil,
                                            workspaceID: id, allowRequests: false, preferences: preferences)
        var retained = false
        defer { if !retained { opening.discard() } }
        try Task.checkCancellation()
        guard let layout = opening.layout, layout.ids.count == entry.pane_count,
              opening.sessions.compactMap({ $0.workspacePane?.id }) == layout.ids,
              opening.sessions.allSatisfy({ $0.workspacePane?.attachment.workspaceID == id &&
                  $0.workspace == target && $0.workspaceApproval == nil && $0.hasMatchingWorkspaceWriter }) else {
            throw AkittyError.core("The workspace changed. List workspaces again.")
        }
        let selected = try await review(layout)
        try Task.checkCancellation()
        guard !selected.isEmpty, selected.count <= RemoteShareSession.maxPanes, selected.isSubset(of: layout.ids) else {
            throw AkittyError.core("Select at least one pane from this workspace.")
        }
        let sessions = opening.sessions.filter { session in
            session.workspacePane.map { selected.contains($0.id) } == true
        }
        let screens = try await withTaskCancellationHandler {
            try await LocalSocket.blocking {
                try sessions.map { session in
                    guard let screen = try session.snapshot(), !screen.exited, screen.error == nil, screen.offset == 0 else {
                        throw AkittyError.core("Every selected pane needs a live screen. Check the workspace on the Mac.")
                    }
                    return screen
                }
            }
        } onCancel: {
            opening.sessions.first?.workspacePane?.attachment.disconnect()
        }
        try Task.checkCancellation()
        guard sessions.allSatisfy(\.hasMatchingWorkspaceWriter) else {
            throw AkittyError.core("The workspace disconnected before sharing could start.")
        }
        let views = zip(sessions, screens).map { TerminalView(borrowing: $0, screen: $1, preferences: preferences) }
        retained = true
        return RemoteWorkspaceLease(target: target, opening: opening, panes: views)
    }

    private var claimed = false

    func claim() throws {
        guard !claimed else { throw AkittyError.core("This workspace is already shared.") }
        claimed = true
    }

    var ready: Bool { opening != nil && panes.allSatisfy(\.canShareWithPhone) }

    func release() {
        guard let opening else { return }
        self.opening = nil
        for pane in panes { pane.shutdown() }
        opening.discard()
    }

    /// Called only after revoking the socket and clearing callbacks. Transfer the
    /// original opening without a detach/reattach race or another SSH connection.
    func transfer(to mount: (WorkspaceOpening) throws -> Void) throws {
        guard let opening, ready else {
            release()
            throw AkittyError.core("The workspace disconnected. Use Shell → Attach Workspace… to try again.")
        }
        self.opening = nil
        for pane in panes { pane.shutdown() }
        do { try mount(opening) }
        catch {
            opening.discard()
            throw error
        }
    }

    deinit { opening?.discard() }
}
