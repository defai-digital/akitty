import Foundation

/// Only the geometry of a new local workspace. Shell settings and the
/// decision to accept review requests belong to separate controls.
enum WorkspaceStarter: String, CaseIterable, Sendable {
    case three, five

    var count: Int { self == .three ? 3 : 5 }
    var title: String {
        self == .three ? "3 shells in 2 tabs (2 + 1)" : "5 shells in 3 tabs (2 + 2 + 1)"
    }

    func accepts(_ layout: WorkspaceLayout) -> Bool {
        guard layout.selected == 1, layout.tabs.count == (count + 1) / 2,
              layout.ids == (1...count).map(UInt32.init) else { return false }
        return layout.tabs.enumerated().allSatisfy { index, tab in
            tab.panes.count == (index == layout.tabs.count - 1 ? 1 : 2)
                && tab.focused == tab.panes.first && tab.weights.allSatisfy { $0 == 1 }
        }
    }
}

/// Layout state belongs to the daemon. Saving it can only reorder or resize
/// existing panes, never launch shells or remove them.
struct WorkspaceLayout: Codable, Equatable, Sendable {
    static let limit = 8
    struct Tab: Codable, Equatable, Sendable {
        let panes: [UInt32]
        let focused: UInt32
        let weights: [UInt32]
    }
    let selected: UInt32
    let tabs: [Tab]
    var ids: [UInt32] { tabs.flatMap(\.panes) }

    func validate() throws {
        guard (1...Self.limit).contains(tabs.count), tabs.contains(where: { $0.focused == selected }),
              tabs.allSatisfy({ (1...Self.limit).contains($0.panes.count) && $0.panes.contains($0.focused)
                  && $0.panes.count == $0.weights.count && $0.weights.allSatisfy { (1...1_000_000).contains($0) } }),
              ids.count <= Self.limit, !ids.contains(0), Set(ids).count == ids.count else {
            throw AkittyError.core("Invalid workspace layout. Attach again with a compatible helper.")
        }
    }
}

enum WorkspacePaneMove: CaseIterable, Sendable {
    case newTab, left, right

    var title: String {
        switch self {
        case .newTab: "To New Tab"
        case .left: "To Tab on Left"
        case .right: "To Tab on Right"
        }
    }
}

extension WorkspaceLayout {
    func movingSelectedPane(_ move: WorkspacePaneMove) -> WorkspaceLayout? {
        guard (try? validate()) != nil, let source = tabs.firstIndex(where: { $0.focused == selected }),
              let slot = tabs[source].panes.firstIndex(of: selected) else { return nil }
        var next = tabs, panes = tabs[source].panes, weights = tabs[source].weights
        panes.remove(at: slot); weights.remove(at: slot)
        // Resolve the destination before removing a possibly empty source tab.
        switch move {
        case .newTab:
            guard !panes.isEmpty else { return nil }
            next.insert(Tab(panes: [selected], focused: selected, weights: [1]), at: source + 1)
        case .left, .right:
            let index = move == .left ? source - 1 : source + 1
            guard tabs.indices.contains(index) else { return nil }
            let destination = tabs[index], count = UInt32(destination.panes.count)
            // Match the helper's split rule. Eight weights of up to 1,000,000 fit in UInt32.
            let mean = (destination.weights.reduce(0, +) + count / 2) / count
            next[index] = Tab(panes: destination.panes + [selected], focused: selected, weights: destination.weights + [mean])
        }
        if panes.isEmpty { next.remove(at: source) }
        else {
            next[source] = Tab(panes: panes, focused: panes[min(slot, panes.count - 1)], weights: panes.count == 1 ? [1] : weights)
        }
        let result = WorkspaceLayout(selected: selected, tabs: next)
        guard (try? result.validate()) != nil, Set(result.ids) == Set(ids) else { return nil }
        return result
    }
}

struct WorkspacePane: Sendable {
    let id: UInt32
    let attachment: WorkspaceAttachment
}

struct WorkspaceOpening: Sendable {
    let layout: WorkspaceLayout?
    let sessions: [TerminalSession]

    init(single: TerminalSession) { layout = nil; sessions = [single] }
    init(layout: WorkspaceLayout, sessions: [TerminalSession]) { self.layout = layout; self.sessions = sessions }

    /// If the window cannot mount every pane, retire even the sessions that
    /// never acquired a view. A retained opening must not keep the writer.
    func discard() {
        for session in sessions {
            session.workspacePane?.attachment.disconnect()
            // No final geometry or core cleanup is pending on an unopened
            // workspace. prepareClose retires the control synchronously.
            _ = session.prepareClose()
        }
    }
}

/// One writer owns the complete layout. Each TerminalSession uses explicit
/// pane operations, its own update offer and an optional private control socket.
final class WorkspaceAttachment: @unchecked Sendable {
    private struct Response: Decodable {
        let workspace_id: String?
        let layout: WorkspaceLayout
        let pane: UInt32?
        let controls: [WorkspaceApproval.Opened]?
        let cleanup_warning: String?
    }
    private struct Creation: Decodable {
        let version: Int
        let ok: Bool
        let error: String?
        let data: Response?
    }
    private let target: WorkspaceTarget
    private let data: WorkspaceConnection
    private let local: Bool
    private let allowRequests: Bool
    let workspaceID: String?
    private let lock = NSLock()
    private var live: Set<UInt32> = []
    private var finalLayout: WorkspaceLayout?
    private var detached = false
    let changes = DispatchQueue(label: "com.defai.akitty.workspace-layout", qos: .userInitiated)
    private static let limit = 32_768

    private init(_ target: WorkspaceTarget, data: WorkspaceConnection, local: Bool, allowRequests: Bool, workspaceID: String?) {
        self.target = target
        self.data = data
        self.local = local
        self.allowRequests = allowRequests
        self.workspaceID = workspaceID
    }

    static func open(_ target: WorkspaceTarget, data: WorkspaceConnection, response: Data, local: Bool = false,
                     instance: String? = nil, allowRequests: Bool = false, workspaceID: String? = nil,
                     requireID: Bool = false) throws -> WorkspaceOpening {
        do {
            let value = try decode(response)
            guard value.pane == nil, !local || target.host == nil, local || !allowRequests,
                  value.workspace_id.map(WorkspaceTarget.validID) ?? !requireID,
                  workspaceID == nil || value.workspace_id == workspaceID,
                  instance == nil || value.controls?.min(by: { ($0.pane ?? 0) < ($1.pane ?? 0) })?.instance == instance else {
                throw AkittyError.core("Workspace identity changed. List workspaces again.")
            }
            let attachment = WorkspaceAttachment(target, data: data, local: local, allowRequests: allowRequests,
                                                 workspaceID: value.workspace_id)
            let sessions = try attachment.install(ids: value.layout.ids, controls: value.controls)
            return WorkspaceOpening(layout: value.layout, sessions: sessions)
        } catch {
            data.disconnect()
            throw error
        }
    }

    enum StarterFailure: LocalizedError {
        case refused(String), interrupted(String), unmounted(String)

        var errorDescription: String? {
            switch self {
            case .refused(let reason): return reason
            case .interrupted: return "Could not confirm the new workspace."
            case .unmounted: return "The workspace was created, but its window did not open."
            }
        }
        var recoverySuggestion: String? {
            switch self {
            case .refused: return nil
            case .interrupted(let cause), .unmounted(let cause):
                return "\(cause)\n\nCheck Shell → Attach Workspace… before trying again. Shell startup files may already have run."
            }
        }
    }

    static func start(_ starter: WorkspaceStarter, target: WorkspaceTarget, data: WorkspaceConnection,
                      settings: [String: Any], reviewed: Bool) throws -> WorkspaceOpening {
        guard target.host == nil else { throw WorkspaceClient.UnsupportedStarter.layout }
        let raw: Data
        do { raw = try data.starterReply(starter, settings: settings, reviewed: reviewed) }
        catch {
            data.disconnect()
            throw StarterFailure.interrupted(error.localizedDescription)
        }
        let reply = raw.count <= limit ? try? JSONDecoder().decode(Creation.self, from: raw) : nil
        if let reply, reply.version == 1, !reply.ok, reply.data == nil, let reason = reply.error, !reason.isEmpty {
            data.disconnect()
            throw StarterFailure.refused(reason)
        }
        do {
            guard let reply, reply.version == 1, reply.ok, reply.error == nil, let value = reply.data,
                  value.pane == nil, let identity = value.workspace_id, WorkspaceTarget.validID(identity) else {
                throw AkittyError.core("Invalid workspace creation reply.")
            }
            try value.layout.validate()
            guard starter.accepts(value.layout) else {
                throw AkittyError.core("The helper returned a different layout.")
            }
            let attachment = WorkspaceAttachment(target, data: data, local: reviewed, allowRequests: reviewed, workspaceID: identity)
            let sessions = try attachment.install(ids: value.layout.ids, controls: value.controls)
            return WorkspaceOpening(layout: value.layout, sessions: sessions)
        } catch {
            data.disconnect()
            throw StarterFailure.interrupted(error.localizedDescription)
        }
    }

    private static func decode(_ payload: Data) throws -> Response {
        guard payload.count <= limit, let response = try? JSONDecoder().decode(Response.self, from: payload) else {
            throw AkittyError.core("Invalid workspace layout response. Attach again.")
        }
        try response.layout.validate()
        return response
    }

    private func install(ids: [UInt32], controls: [WorkspaceApproval.Opened]?) throws -> [TerminalSession] {
        let records = controls ?? []
        if local {
            guard records.count == ids.count, Set(records.compactMap(\.pane)) == Set(ids),
                  Set(records.map(\.instance)).count == ids.count, records.allSatisfy(\.valid) else {
                throw AkittyError.core("Invalid workspace pane identities. Attach again.")
            }
        } else if controls != nil {
            throw AkittyError.core("Unexpected workspace controls on a terminal connection.")
        }
        return try ids.map { id in
            let approval: WorkspaceApproval?
            if allowRequests {
                guard let opened = records.first(where: { $0.pane == id }) else {
                    throw AkittyError.core("Missing approval identity for this pane.")
                }
                approval = try WorkspaceApproval.bind(target, data: data, opened: opened)
            } else { approval = nil }
            guard lock.withLock({ !detached && live.insert(id).inserted }) else {
                throw AkittyError.core("Workspace detached or pane already open.")
            }
            return TerminalSession(workspace: target, connection: data, approval: approval,
                                   pane: WorkspacePane(id: id, attachment: self))
        }
    }

    func save(_ layout: WorkspaceLayout) throws {
        try layout.validate()
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(layout))
        _ = try data.payload(["op": "save_layout", "layout": fields], limit: Self.limit)
    }

    func add(relativeTo source: UInt32, split: Bool, layout: WorkspaceLayout) throws ->
        (session: TerminalSession, layout: WorkspaceLayout) {
        var groups = layout.tabs.map(\.panes)
        guard let tab = groups.firstIndex(where: { $0.contains(source) }) else {
            throw AkittyError.core("Choose an existing workspace pane.")
        }
        try save(layout)
        let raw = try data.addPaneReply(relativeTo: source, split: split, limit: Self.limit)
        let reply = try? JSONDecoder().decode(Creation.self, from: raw)
        // Capacity or launch failures leave the original writer usable.
        if let reply, reply.version == 1, !reply.ok, reply.data == nil, let reason = reply.error {
            throw AkittyError.core(reason)
        }
        do {
            guard let reply, reply.version == 1, reply.ok, reply.error == nil, let response = reply.data,
                  let id = response.pane, response.layout.selected == id else {
                throw AkittyError.core("Cannot verify whether the pane opened. Attach again to check.")
            }
            try response.layout.validate()
            if split { groups[tab].append(id) } else { groups.insert([id], at: tab + 1) }
            guard response.layout.tabs.map(\.panes) == groups else {
                throw AkittyError.core("The workspace changed while opening a pane. Attach again.")
            }
            return (try install(ids: [id], controls: response.controls)[0], response.layout)
        } catch {
            // Never repeat a creation after an ambiguous reply or failed
            // control bind. A fresh attachment recovers the live layout.
            data.disconnect()
            throw error
        }
    }

    func end(_ sessions: [TerminalSession], layout: WorkspaceLayout) throws -> (WorkspaceLayout, String?) {
        let ids = sessions.compactMap { $0.workspacePane?.id }
        guard !ids.isEmpty, ids.count == sessions.count, ids.count < layout.ids.count,
              sessions.allSatisfy({ $0.workspacePane?.attachment === self }) else {
            throw AkittyError.core("Choose panes in this workspace and leave one open.")
        }
        try save(layout)
        // An expected control EOF must not tear down sibling data channels.
        sessions.forEach { $0.workspaceApproval?.retire() }
        do {
            let payload = try data.payload(["op": "end_panes", "panes": ids], limit: Self.limit)
            let response = try Self.decode(payload)
            guard Set(response.layout.ids) == Set(layout.ids).subtracting(ids), response.controls == nil else {
                throw AkittyError.core("The remaining workspace panes could not be verified. Attach again.")
            }
            return (response.layout, response.cleanup_warning)
        } catch {
            data.disconnect()
            throw error
        }
    }

    /// Drain the last geometry edit off the main actor during normal shutdown.
    /// Control sockets are revoked synchronously as each pane closes.
    func finish(with layout: WorkspaceLayout) {
        lock.withLock { finalLayout = layout }
    }

    func release(_ id: UInt32) -> @Sendable () throws -> Void {
        let last = lock.withLock { () -> (Bool, WorkspaceLayout?) in
            live.remove(id)
            guard live.isEmpty else { return (false, nil) }
            detached = true
            return (true, finalLayout)
        }
        guard last.0 else { return {} }
        guard let layout = last.1, data.isConnected else { data.disconnect(); return {} }
        return { [self] in
            defer { data.disconnect() }
            try changes.sync { try save(layout) }
        }
    }

    func disconnect() {
        lock.withLock { detached = true; finalLayout = nil }
        data.disconnect()
    }
}
