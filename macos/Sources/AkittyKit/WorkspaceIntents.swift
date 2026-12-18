import AppIntents
import AppKit
import CoreTransferable

/// A separate entity keeps attached workspaces out of actions that accept an
/// ordinary TerminalEntity, particularly Request Command. Neither the SSH
/// destination nor terminal-controlled titles or output are exported.
public struct WorkspacePaneEntity: AppEntity, Transferable {
    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "AkiTTY Workspace Pane"
    public static let defaultQuery = WorkspacePaneEntityQuery()
    public let id: String
    @Property(title: "Name") var name: String
    @Property(title: "Connection") var connection: String
    @Property(title: "Last Observed State") var state: String

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(connection) · \(state)")
    }
    var summary: String { "\(name) (\(connection)). Last observed state: \(state)." }
    public static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.summary)
    }

    init(id: String, name: String, connection: String, state: String) {
        self.id = id; self.name = name; self.connection = connection; self.state = state
    }
}

public struct WorkspacePaneEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}
    @MainActor public func entities(for identifiers: [String]) async throws -> [WorkspacePaneEntity] {
        try PaneQueryLimits.check(identifiers)
        let app = try AkittyApplication.intentApplication()
        return try identifiers.compactMap { id in
            do { return try app.resolveWorkspaceIntent(id).2 }
            catch AkittyError.core { return nil } // Omit expired references, propagate cancellation.
        }
    }
    @MainActor public func entities(matching string: String) async throws -> [WorkspacePaneEntity] {
        try Task.checkCancellation()
        guard string.utf8.count <= PaneQueryLimits.searchBytes else { return [] }
        let search = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let entities = try AkittyApplication.intentApplication().workspaceEntities()
        // A workspace can reach Pane 10 after closing earlier panes. Match
        // whole label components so Pane 1 and Window 1 stay unambiguous.
        if search.contains("·") || search.range(of: #"^(?:Pane|Window) [0-9]+$"#,
                                                 options: [.regularExpression, .caseInsensitive]) != nil {
            return entities.filter { " · \($0.name) · ".localizedCaseInsensitiveContains(" · \(search) · ") }
        }
        return entities.filter { $0.name.localizedStandardContains(search) }
    }
    @MainActor public func suggestedEntities() async throws -> [WorkspacePaneEntity] { try await allEntities() }
    @MainActor public func allEntities() async throws -> [WorkspacePaneEntity] {
        try AkittyApplication.intentApplication().workspaceEntities()
    }
}

extension AkittyApplication {
    func workspaceIntentID(for terminal: TerminalView) -> String {
        // The view's ID expires on detach, even if the same daemon pane
        // reappears. Do not persist a daemon identity or use a name for lookup.
        "\(intentInstance)/workspace/\(terminal.session.id)"
    }

    private func workspaceEntity(for terminal: TerminalView, in window: TerminalWindow) -> WorkspacePaneEntity? {
        guard !terminal.isShutdown, let target = terminal.session.workspace,
              WorkspaceTarget.validName(target.name), !terminal.session.workspaceDisconnected else { return nil }
        let number = terminal.session.workspacePane?.id ?? 1
        var name = "\(target.name) · Pane \(number)"
        if target.host != nil {
            // Distinguish identically named SSH workspaces in the picker
            // without including the user or destination in a spoken label.
            let matches = windows.filter { $0.workspace?.host != nil && $0.workspace?.name == target.name }
            if matches.count > 1, let index = matches.firstIndex(where: { $0 === window }) {
                name += " · Window \(index + 1)"
            }
        }
        let state: String
        if terminal.workspaceDisplayState == .stale { state = WorkspaceDisplayState.stale.label }
        else if terminal.workspaceDisplayState == .failed { state = WorkspaceDisplayState.failed.label }
        else if let snapshot = terminal.snapshot {
            if snapshot.exited { state = "Shell exited" }
            else if snapshot.control?.agent == true { state = "Agent controls input" }
            else { state = "Attached" }
        } else { state = "Waiting for screen" }
        return WorkspacePaneEntity(id: workspaceIntentID(for: terminal), name: name,
                                   connection: target.host == nil ? "This Mac" : "SSH", state: state)
    }

    func workspaceEntities(in selected: TerminalWindow? = nil) -> [WorkspacePaneEntity] {
        var result: [WorkspacePaneEntity] = []
        for window in windows where window.workspace != nil && (selected == nil || selected === window) {
            for pane in window.panes {
                if let entity = workspaceEntity(for: pane.terminal, in: window) { result.append(entity) }
                if result.count == PaneQueryLimits.count { return result }
            }
        }
        return result
    }

    func resolveWorkspaceIntent(_ id: String) throws -> (TerminalWindow, TerminalView, WorkspacePaneEntity) {
        try Task.checkCancellation()
        guard id.utf8.count <= PaneQueryLimits.idBytes else { throw AkittyError.core("Invalid workspace pane reference.") }
        for window in windows where window.workspace != nil {
            for pane in window.panes where workspaceIntentID(for: pane.terminal) == id {
                if let entity = workspaceEntity(for: pane.terminal, in: window) { return (window, pane.terminal, entity) }
            }
        }
        throw AkittyError.core("That workspace pane is no longer attached. Run Attach AkiTTY Workspace or list the current panes again.")
    }
}

public struct AttachWorkspaceIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Attach AkiTTY Workspace"
    public static let description = IntentDescription("Choose a machine and an existing workspace in AkiTTY. Returns its current panes. New attachments have agent requests turned off.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<[WorkspacePaneEntity]> {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        NSApp.activate(ignoringOtherApps: true)
        let window = try await app.chooseWorkspace(fromShortcuts: true)
        try Task.checkCancellation()
        let panes = app.workspaceEntities(in: window)
        guard !panes.isEmpty else { throw AkittyError.core("The selected workspace is no longer connected.") }
        return .result(value: panes)
    }
}

public struct ListWorkspacePanesIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "List AkiTTY Workspace Panes"
    public static let description = IntentDescription("List up to 256 attached local and SSH workspace panes without opening a connection. Excludes terminal output and SSH destinations.")
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<[WorkspacePaneEntity]> {
        try Task.checkCancellation()
        return .result(value: try AkittyApplication.intentApplication().workspaceEntities())
    }
}

public struct GetWorkspacePaneStatusIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Get AkiTTY Workspace Pane Status"
    public static let description = IntentDescription("Get the last state observed by AkiTTY for an attached pane. Does not contact a host or read terminal output.")
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Workspace Pane") var pane: WorkspacePaneEntity
    public static var parameterSummary: some ParameterSummary { Summary("Get workspace status of \(\.$pane)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<WorkspacePaneEntity> & ProvidesDialog {
        try Task.checkCancellation()
        let (_, _, current) = try AkittyApplication.intentApplication().resolveWorkspaceIntent(pane.id)
        return .result(value: current, dialog: "\(current.summary)")
    }
}

public struct FocusWorkspacePaneIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Focus AkiTTY Workspace Pane"
    public static let description = IntentDescription("Show an already attached workspace pane. Does not attach, create a shell, or send a command.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Workspace Pane") var pane: WorkspacePaneEntity
    public static var parameterSummary: some ParameterSummary { Summary("Focus workspace pane \(\.$pane)") }
    @MainActor public func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let (window, terminal, _) = try app.resolveWorkspaceIntent(pane.id)
        try app.showIntentWindow(window)
        window.focus(terminal)
        return .result()
    }
}
