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
                && tab.focused == tab.panes.first && tab.rowWeights == nil && tab.validGeometry
                && tab.weights.allSatisfy { $0 == 1 }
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
        let rowWeights: [[UInt32]]?

        enum CodingKeys: String, CodingKey {
            case panes, focused, weights, rowWeights = "row_weights"
        }

        init(panes: [UInt32], focused: UInt32, weights: [UInt32], rowWeights: [[UInt32]]? = nil) {
            self.panes = panes; self.focused = focused; self.weights = weights; self.rowWeights = rowWeights
        }

        var validGeometry: Bool {
            func valid(_ shares: [UInt32]) -> Bool {
                (1...WorkspaceLayout.limit).contains(shares.count) && shares.allSatisfy { (1...1_000_000).contains($0) }
            }
            guard valid(weights) else { return false }
            guard let rowWeights else { return weights.count == panes.count }
            return rowWeights.count == weights.count && weights.count < panes.count &&
                rowWeights.allSatisfy { valid($0) && ($0.count > 1 || $0[0] == 1) } &&
                rowWeights.reduce(0) { $0 + $1.count } == panes.count
        }
    }
    struct WindowSize: Codable, Equatable, Sendable {
        let width: Int
        let height: Int

        var isValid: Bool { (400...16_384).contains(width) && (250...16_384).contains(height) }
    }

    let selected: UInt32
    let tabs: [Tab]
    var windowSize: WindowSize? = nil

    enum CodingKeys: String, CodingKey {
        case selected, tabs, windowSize = "window_size"
    }

    var ids: [UInt32] { tabs.flatMap(\.panes) }
    var hasStacks: Bool { tabs.contains { $0.rowWeights != nil } }

    func validate() throws {
        guard windowSize?.isValid != false,
              (1...Self.limit).contains(tabs.count), tabs.contains(where: { $0.focused == selected }),
              tabs.allSatisfy({ (1...Self.limit).contains($0.panes.count) && $0.panes.contains($0.focused)
                  && $0.validGeometry }),
              ids.count <= Self.limit, !ids.contains(0), Set(ids).count == ids.count else {
            throw AkittyError.core("Invalid workspace layout. Attach again with a compatible helper.")
        }
    }
}

enum WorkspacePlacement: String, Sendable {
    case tab, split, below
}

extension WorkspaceLayout.Tab {
    /// Pane IDs are in reading order within each column. Only consume
    /// column ranges from a validated layout.
    var columnRanges: [Range<Int>] {
        guard let rowWeights else { return panes.indices.map { $0..<($0 + 1) } }
        var offset = 0
        return rowWeights.map { heights in
            defer { offset += heights.count }
            return offset..<(offset + heights.count)
        }
    }

    // Match the helper's split rule. At most eight weights of 1,000,000.
    private func mean(_ values: [UInt32]) -> UInt32 {
        let count = UInt32(values.count)
        return (values.reduce(0, +) + count / 2) / count
    }

    fileprivate func appendingColumn(_ id: UInt32) -> Self {
        Self(panes: panes + [id], focused: id, weights: weights + [mean(weights)],
             rowWeights: rowWeights.map { $0 + [[1]] })
    }

    fileprivate func inserting(_ id: UInt32, below slot: Int) -> Self? {
        let ranges = columnRanges
        guard let column = ranges.firstIndex(where: { $0.contains(slot) }) else { return nil }
        var ids = panes
        var rows = rowWeights ?? Array(repeating: [1], count: weights.count)
        let height = mean(rows[column])
        rows[column].insert(height, at: slot - ranges[column].lowerBound + 1)
        ids.insert(id, at: slot + 1)
        return Self(panes: ids, focused: id, weights: weights, rowWeights: rows)
    }

    fileprivate func removing(_ removed: Set<UInt32>) -> Self? {
        guard !removed.isDisjoint(with: panes) else { return self }
        let ids = panes.filter { !removed.contains($0) }
        guard !ids.isEmpty, let slot = panes.firstIndex(of: focused) else { return nil }
        let focus = panes[slot...].first { !removed.contains($0) } ?? ids[ids.count - 1]
        var widths: [UInt32] = [], rows: [[UInt32]] = []
        for (index, range) in columnRanges.enumerated() {
            let heights = range.filter { !removed.contains(panes[$0]) }.map { rowWeights?[index][$0 - range.lowerBound] ?? 1 }
            guard !heights.isEmpty else { continue }
            widths.append(weights[index])
            rows.append(heights.count == 1 ? [1] : heights)
        }
        return Self(panes: ids, focused: focus, weights: widths.count == 1 ? [1] : widths,
                    rowWeights: rows.count == ids.count ? nil : rows)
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
    func addingPane(_ id: UInt32, relativeTo source: UInt32, placement: WorkspacePlacement, selectNew: Bool = true) -> Self? {
        guard (try? validate()) != nil, ids.count < Self.limit, id > 0, !ids.contains(id),
              let index = tabs.firstIndex(where: { $0.panes.contains(source) }),
              let slot = tabs[index].panes.firstIndex(of: source) else { return nil }
        var next = tabs
        switch placement {
        case .tab: next.insert(Tab(panes: [id], focused: id, weights: [1]), at: index + 1)
        case .split: next[index] = tabs[index].appendingColumn(id)
        case .below:
            guard let updated = tabs[index].inserting(id, below: slot) else { return nil }
            next[index] = updated
        }
        if !selectNew && placement != .tab {
            let tab = next[index]
            next[index] = Tab(panes: tab.panes, focused: tabs[index].focused, weights: tab.weights, rowWeights: tab.rowWeights)
        }
        return Self(selected: selectNew ? id : selected, tabs: next, windowSize: windowSize)
    }

    /// Keep the next surviving neighbour in the original order, or the
    /// previous one if no pane or tab remains to the right.
    func removingPanes(_ removed: [UInt32]) -> WorkspaceLayout? {
        let unique = Set(removed)
        guard (try? validate()) != nil, let index = tabs.firstIndex(where: { $0.focused == selected }),
              !removed.isEmpty, unique.count == removed.count, unique.isStrictSubset(of: ids) else { return nil }
        let next = tabs.map { $0.removing(unique) }
        let survivors = next.compactMap { $0 }
        guard let selected = next[index...].compactMap({ $0 }).first ?? survivors.last else { return nil }
        return Self(selected: selected.focused, tabs: survivors, windowSize: windowSize)
    }

    func movingSelectedPane(_ move: WorkspacePaneMove) -> WorkspaceLayout? {
        guard (try? validate()) != nil, let source = tabs.firstIndex(where: { $0.focused == selected }) else { return nil }
        var next = tabs
        let remaining = tabs[source].removing([selected])
        // Resolve the destination before removing a possibly empty source tab.
        switch move {
        case .newTab:
            guard remaining != nil else { return nil }
            next.insert(Tab(panes: [selected], focused: selected, weights: [1]), at: source + 1)
        case .left, .right:
            let index = move == .left ? source - 1 : source + 1
            guard tabs.indices.contains(index) else { return nil }
            next[index] = tabs[index].appendingColumn(selected)
        }
        if let remaining { next[source] = remaining } else { next.remove(at: source) }
        let result = WorkspaceLayout(selected: selected, tabs: next, windowSize: windowSize)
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
        let supports_window_size: Bool?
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
    let supportsStacks: Bool
    let supportsWindowSize: Bool
    let paneLimit: Int
    var limitMessage: String {
        "This workspace has reached its limit of \(paneLimit) \(paneLimit == 1 ? "pane" : "panes")."
    }
    private let lock = NSLock()
    private var live: Set<UInt32> = []
    private var finalLayout: WorkspaceLayout?
    private var detached = false
    let changes = DispatchQueue(label: "com.defai.akitty.workspace-layout", qos: .userInitiated)
    private static let limit = 32_768

    private init(_ target: WorkspaceTarget, data: WorkspaceConnection, local: Bool, allowRequests: Bool,
                 opening: Response, supportsStacks: Bool, paneLimit: Int) {
        supportsWindowSize = target.host == nil && data.sshHost == nil && opening.workspace_id != nil
            && opening.supports_window_size == true
        self.target = target
        self.data = data
        self.local = local
        self.allowRequests = allowRequests
        workspaceID = opening.workspace_id
        self.supportsStacks = supportsStacks
        self.paneLimit = paneLimit
    }

    // Remote and older writers can still mount the same panes. Never
    // apply another host's point dimensions or echo them in a later save.
    private func usableLayout(_ reported: WorkspaceLayout) -> WorkspaceLayout {
        var result = reported
        if !supportsWindowSize { result.windowSize = nil }
        return result
    }

    static func open(_ target: WorkspaceTarget, data: WorkspaceConnection, response: Data, local: Bool = false,
                     instance: String? = nil, allowRequests: Bool = false, workspaceID: String? = nil,
                     requireID: Bool = false, supportsStacks: Bool = false,
                     paneLimit: Int = WorkspaceLayout.limit) throws -> WorkspaceOpening {
        do {
            let value = try decode(response)
            guard (1...WorkspaceLayout.limit).contains(paneLimit), value.layout.ids.count <= paneLimit else {
                throw AkittyError.core("Workspace layout exceeds the helper's pane limit. List workspaces again.")
            }
            guard (!supportsStacks || value.workspace_id != nil), supportsStacks || !value.layout.hasStacks else {
                throw AkittyError.core("The helper returned incompatible workspace columns. List workspaces again.")
            }
            guard value.pane == nil, !local || target.host == nil, local || !allowRequests,
                  value.workspace_id.map(WorkspaceTarget.validID) ?? !requireID,
                  workspaceID == nil || value.workspace_id == workspaceID,
                  instance == nil || value.controls?.min(by: { ($0.pane ?? 0) < ($1.pane ?? 0) })?.instance == instance else {
                throw AkittyError.core("Workspace identity changed. List workspaces again.")
            }
            let attachment = WorkspaceAttachment(target, data: data, local: local, allowRequests: allowRequests,
                                                 opening: value, supportsStacks: supportsStacks, paneLimit: paneLimit)
            let sessions = try attachment.install(ids: value.layout.ids, controls: value.controls)
            return WorkspaceOpening(layout: attachment.usableLayout(value.layout), sessions: sessions)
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
                      settings: [String: Any], reviewed: Bool, supportsStacks: Bool = false,
                      paneLimit: Int = WorkspaceLayout.limit) throws -> WorkspaceOpening {
        guard target.host == nil else { throw WorkspaceClient.UnsupportedStarter.layout }
        guard (starter.count...WorkspaceLayout.limit).contains(paneLimit) else {
            throw WorkspaceClient.UnsupportedStarter.capacity(paneLimit)
        }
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
            guard value.layout.windowSize == nil, starter.accepts(value.layout) else {
                throw AkittyError.core("The helper returned a different layout.")
            }
            let attachment = WorkspaceAttachment(target, data: data, local: reviewed, allowRequests: reviewed,
                                                 opening: value, supportsStacks: supportsStacks, paneLimit: paneLimit)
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

    /// A detached pane must not borrow the writer still serving its siblings.
    func owns(_ pane: UInt32, target: WorkspaceTarget, writer: WorkspaceConnection) -> Bool {
        self.target == target && data === writer && lock.withLock { !detached && live.contains(pane) }
    }

    func save(_ layout: WorkspaceLayout) throws {
        try layout.validate()
        guard layout.ids.count <= paneLimit else { throw AkittyError.core(limitMessage) }
        guard supportsStacks || !layout.hasStacks else { throw AkittyError.core("This helper cannot save stacked panes.") }
        guard supportsWindowSize || layout.windowSize == nil else { throw AkittyError.core("This helper cannot save window sizes.") }
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(layout))
        _ = try data.payload(["op": "save_layout", "layout": fields], limit: Self.limit)
    }

    private func matches(_ layout: WorkspaceLayout, expected: WorkspaceLayout) -> Bool {
        if supportsStacks { return layout == expected }
        return !layout.hasStacks && layout.windowSize == expected.windowSize &&
            layout.tabs.map(\.panes) == expected.tabs.map(\.panes)
    }

    func add(relativeTo source: UInt32, placement: WorkspacePlacement, layout: WorkspaceLayout) throws ->
        (session: TerminalSession, layout: WorkspaceLayout) {
        guard supportsStacks || placement != .below else {
            throw AkittyError.core("This helper cannot split a pane below. Use a newer workspace helper.")
        }
        guard layout.ids.contains(source) else {
            throw AkittyError.core("Choose an existing workspace pane.")
        }
        guard layout.ids.count < paneLimit else { throw AkittyError.core(limitMessage) }
        try save(layout)
        let raw = try data.addPaneReply(relativeTo: source, placement: placement, limit: Self.limit)
        let reply = try? JSONDecoder().decode(Creation.self, from: raw)
        // Capacity or launch failures leave the original writer usable.
        if let reply, reply.version == 1, !reply.ok, reply.data == nil, let reason = reply.error, !reason.isEmpty {
            throw AkittyError.core(reason)
        }
        do {
            guard let reply, reply.version == 1, reply.ok, reply.error == nil, let response = reply.data,
                  response.workspace_id == nil || response.workspace_id == workspaceID,
                  let id = response.pane, response.layout.selected == id else {
                throw AkittyError.core("Cannot verify whether the pane opened. Attach again to check.")
            }
            try response.layout.validate()
            let committed = usableLayout(response.layout)
            guard let expected = layout.addingPane(id, relativeTo: source, placement: placement),
                  matches(committed, expected: expected) else {
                throw AkittyError.core("The workspace changed while opening a pane. Attach again.")
            }
            return (try install(ids: [id], controls: response.controls)[0], committed)
        } catch {
            // Never repeat a creation after an ambiguous reply or failed
            // control bind. A fresh attachment recovers the live layout.
            data.disconnect()
            throw error
        }
    }

    func end(_ sessions: [TerminalSession], layout: WorkspaceLayout) throws -> (WorkspaceLayout, String?) {
        let ids = sessions.compactMap { $0.workspacePane?.id }
        guard ids.count == sessions.count, let expected = layout.removingPanes(ids),
              sessions.allSatisfy({ $0.workspacePane?.attachment === self }) else {
            throw AkittyError.core("Choose panes in this workspace and leave one open.")
        }
        try save(layout)
        // An expected control EOF must not tear down sibling data channels.
        sessions.forEach { $0.workspaceApproval?.retire() }
        do {
            let payload = try data.payload(["op": "end_panes", "panes": ids], limit: Self.limit)
            let response = try Self.decode(payload)
            let committed = usableLayout(response.layout)
            guard response.pane == nil, response.workspace_id == nil || response.workspace_id == workspaceID,
                  response.controls == nil, matches(committed, expected: expected) else {
                throw AkittyError.core("The remaining workspace panes could not be verified. Attach again.")
            }
            return (committed, response.cleanup_warning)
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
