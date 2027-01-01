import AppKit
import AppIntents
import CoreTransferable
import UniformTypeIdentifiers

public struct AkittyIntents: AppIntentsPackage {}

/// Typed copies of the spoken readiness and ownership text, so a shortcut can filter
/// or branch on a fixed case instead of matching a sentence.
public enum TerminalReadiness: String, AppEnum {
    case idle, busy, edited, exited, unknown
    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "AkiTTY Shell Readiness"
    public static let caseDisplayRepresentations: [TerminalReadiness: DisplayRepresentation] = [
        .idle: "Idle Prompt", .busy: "Busy", .edited: "Input Entered", .exited: "Shell Exited", .unknown: "Unknown",
    ]
}

public enum TerminalInputOwner: String, AppEnum {
    case human, agent, unknown
    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "AkiTTY Input Owner"
    public static let caseDisplayRepresentations: [TerminalInputOwner: DisplayRepresentation] = [
        .human: "Human", .agent: "Agent", .unknown: "Unknown",
    ]
}

/// Session identifiers include the app instance: a saved shortcut must never
/// resolve an old pane identifier to a different shell after an app restart.
public struct TerminalEntity: AppEntity, Transferable {
    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "AkiTTY Terminal"
    public static let defaultQuery = TerminalEntityQuery()
    public let id: String
    @Property(title: "Name") var name: String
    @Property(title: "Pane Location") var paneLocation: String
    @Property(title: "Reported Status") var reportedStatus: String
    @Property(title: "Input Ownership") var inputOwnership: String
    @Property(title: "Shell Readiness") var shellReadiness: String
    @Property(title: "Readiness") var readiness: TerminalReadiness
    @Property(title: "Input Owner") var inputOwner: TerminalInputOwner
    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(paneLocation) · \(reportedStatus)")
    }
    var summary: String { "\(paneLocation). \(name): \(reportedStatus). \(inputOwnership). \(shellReadiness)." }
    public static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.summary)
    }
    init(id: String, name: String, paneLocation: String, reportedStatus: String,
         inputOwnership: String = "Input ownership unavailable", shellReadiness: String = "Integrated shell state unavailable",
         readiness: TerminalReadiness = .unknown, inputOwner: TerminalInputOwner = .unknown) {
        self.id = id; self.name = name; self.paneLocation = paneLocation; self.reportedStatus = reportedStatus
        self.inputOwnership = inputOwnership; self.shellReadiness = shellReadiness
        self.readiness = readiness; self.inputOwner = inputOwner
    }
}

enum TerminalSpeech {
    static func list(_ entities: [TerminalEntity]) -> String {
        guard !entities.isEmpty else { return "No AkiTTY terminal panes are open." }
        if entities.count == 1 { return "One AkiTTY terminal pane is open: \(entities[0].name)." }
        let names = entities.prefix(3).map { pane in
            // A duplicate might be outside the three names spoken aloud.
            let duplicate = entities.contains { $0.id != pane.id && $0.name.localizedCaseInsensitiveCompare(pane.name) == .orderedSame }
            return duplicate ? "\(pane.name) in \(pane.paneLocation)" : pane.name
        }.joined(separator: ", ")
        let remainder: String
        switch entities.count {
        case ...3: remainder = ""
        case 4: remainder = " There is one more pane."
        default: remainder = " There are \(entities.count - 3) more panes."
        }
        return "There are \(entities.count) open AkiTTY terminal panes: \(names).\(remainder)"
    }
}

enum PaneQueryLimits {
    static let count = 256
    static let idBytes = 128
    static let searchBytes = 512
    static func check(_ identifiers: [String]) throws {
        try Task.checkCancellation()
        guard identifiers.count <= count else { throw AkittyError.core("Choose at most \(count) panes at a time.") }
    }
}

public struct TerminalEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    public init() {}
    @MainActor public func entities(for identifiers: [String]) async throws -> [TerminalEntity] {
        try PaneQueryLimits.check(identifiers)
        let entities = try AkittyApplication.intentApplication().terminalEntities()
        return try identifiers.compactMap { id in
            try Task.checkCancellation()
            guard id.utf8.count <= PaneQueryLimits.idBytes else { return nil }
            return entities.first { $0.id == id }
        }
    }
    @MainActor public func entities(matching string: String) async throws -> [TerminalEntity] {
        try Task.checkCancellation()
        guard string.utf8.count <= PaneQueryLimits.searchBytes else { return [] }
        let search = string.trimmingCharacters(in: .whitespacesAndNewlines)
        let entities = try AkittyApplication.intentApplication().terminalEntities()
        // A program can set its own title. A complete position must only
        // match the host's layout, even when that position no longer exists.
        let position = #"^(?:Window [0-9]+|Quick Terminal), Tab [0-9]+, Pane [0-9]+$"#
        if search.range(of: position, options: [.regularExpression, .caseInsensitive]) != nil {
            return entities.filter { $0.paneLocation.caseInsensitiveCompare(search) == .orderedSame }
        }
        return entities.filter { $0.name.localizedStandardContains(search) }
    }
    @MainActor public func suggestedEntities() async throws -> [TerminalEntity] { try await allEntities() }
    @MainActor public func allEntities() async throws -> [TerminalEntity] {
        try AkittyApplication.intentApplication().terminalEntities()
    }
}

extension ShellState {
    var readiness: TerminalReadiness {
        if exited == true { return .exited }
        guard let shell else { return .unknown }
        // The core always sends a shell summary. Before the first prompt or command mark, for
        // example without shell integration, it cannot tell a busy shell from a silent one.
        guard shell.ready else { return shell.last_command_id == 0 ? .unknown : .busy }
        // The shell's last prompt mark can outlive the user's first keystroke.
        return control?.prompt_edited == true ? .edited : .idle
    }
    var shortcutReadiness: String {
        // Saved shortcuts match these sentences, so keep their wording and cases.
        if exited == true { return "Shell exited" }
        guard let shell else { return "Integrated shell state unavailable" }
        guard shell.ready else { return "Shell does not report an idle prompt" }
        return readiness == .edited ? "Input entered since the last prompt" : "Shell reports an idle prompt"
    }
    var inputOwner: TerminalInputOwner { control.map { $0.agent ? .agent : .human } ?? .unknown }
}

extension AkittyApplication {
    static func intentApplication() throws -> AkittyApplication {
        try Task.checkCancellation()
        guard let app = NSApp?.delegate as? AkittyApplication else {
            throw AkittyError.core("Open the installed AkiTTY app before using this action.")
        }
        return app
    }
    func intentID(for terminal: TerminalView) -> String { "\(intentInstance)/\(terminal.session.id)" }
    /// Use the layout even for background tabs whose views have no NSWindow.
    /// Position is a display hint. Only the session identifier selects a target.
    private var ordinaryIntentPanes: [(window: TerminalWindow, view: TerminalView, location: String)] {
        var result: [(TerminalWindow, TerminalView, String)] = []
        var number = 0
        for window in windows where window.workspace == nil {
            if window.quickDismiss == nil { number += 1 }
            let label = window.quickDismiss == nil ? "Window \(number)" : "Quick Terminal"
            for (tab, item) in window.tabs.tabViewItems.enumerated() {
                guard let split = item.view as? NSSplitView else { continue }
                for (index, view) in split.arrangedSubviews.enumerated() {
                    guard let terminal = (view as? TerminalPane)?.terminal,
                          !terminal.isShutdown, terminal.session.workspace == nil else { continue }
                    result.append((window, terminal, "\(label), Tab \(tab + 1), Pane \(index + 1)"))
                }
            }
        }
        return result
    }
    func terminalEntities() throws -> [TerminalEntity] {
        try ordinaryIntentPanes.map { pane in
            try Task.checkCancellation()
            return try terminalEntity(for: pane.view, location: pane.location)
        }
    }
    /// Status from the core's non-consuming read, so asking Siri never takes the pane's bell or clipboard events.
    private func terminalEntity(for terminal: TerminalView, location: String) throws -> TerminalEntity {
        let state = try terminal.session.shellState()
        let title = String(TabTitle.stable(ProgramStatusRecord.displayText(state.title ?? "Terminal")).prefix(80))
        let status = state.exited == true ? "Exited" : state.program_status?.active.map {
            "Program reports \($0.state); result not verified"
        } ?? "No program status reported"
        let ownership = state.control.map { $0.agent ? "Agent-controlled input" : "Human-controlled input" }
            ?? "Input ownership unavailable"
        return TerminalEntity(id: intentID(for: terminal), name: title.isEmpty ? "Terminal" : title, paneLocation: location,
                              reportedStatus: status, inputOwnership: ownership, shellReadiness: state.shortcutReadiness,
                              readiness: state.readiness, inputOwner: state.inputOwner)
    }
    func resolveIntentTerminal(_ id: String) throws -> (TerminalWindow, TerminalView) {
        try Task.checkCancellation()
        guard id.utf8.count <= PaneQueryLimits.idBytes else { throw AkittyError.core("Invalid terminal reference.") }
        if let pane = ordinaryIntentPanes.first(where: { intentID(for: $0.view) == id }) {
            return (pane.window, pane.view)
        }
        throw AkittyError.core("That terminal is no longer open. Choose a current AkiTTY terminal.")
    }
    @discardableResult func focusIntentTerminal(_ id: String) throws -> TerminalView {
        let (window, terminal) = try resolveIntentTerminal(id)
        try showIntentWindow(window)
        window.focus(terminal)
        return terminal
    }
    func showIntentWindow(_ window: TerminalWindow) throws {
        try revealQuickTerminalIfNeeded(window)
        window.window?.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.window?.makeKeyAndOrderFront(nil)
    }
    /// Read the current layout and core state even before a new pane's first UI snapshot.
    func intentEntity(for terminal: TerminalView) throws -> TerminalEntity {
        guard let pane = ordinaryIntentPanes.first(where: { $0.view === terminal }) else {
            throw AkittyError.core("The terminal is unavailable.")
        }
        return try terminalEntity(for: terminal, location: pane.location)
    }
}

public struct NewTerminalIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "New AkiTTY Terminal"
    public static let description = IntentDescription("Open a new terminal window using your configured shell and directory. Does not run a supplied command.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let window = try app.createTerminalWindow()
        try app.showIntentWindow(window)
        guard let terminal = window.active else {
            throw AkittyError.core("The new terminal is unavailable.")
        }
        return .result(value: try app.intentEntity(for: terminal))
    }
}

public struct OpenFolderInTerminalIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Open Folder in AkiTTY"
    public static let description = IntentDescription("Open a new terminal window in an existing folder. Does not run a command.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Folder", description: "An existing folder to open in a new terminal window.", supportedContentTypes: [.folder])
    var folder: IntentFile
    public static var parameterSummary: some ParameterSummary { Summary("Open \(\.$folder)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        guard let url = folder.fileURL else { throw AkittyError.core("Choose an existing folder to open in AkiTTY.") }
        // Shortcuts can hand over a security-scoped folder; hold access while the
        // shell starts, then release it even when validation fails.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let path = url.standardizedFileURL.path
        guard url.isFileURL, TerminalWindow.existingDirectory(path) else {
            throw AkittyError.core("Choose an existing folder to open in AkiTTY.")
        }
        let window = try app.createTerminalWindow(directory: path)
        try app.showIntentWindow(window)
        guard let terminal = window.selectedPane else { throw AkittyError.core("The new terminal is unavailable.") }
        return .result(value: try app.intentEntity(for: terminal))
    }
}

public struct NewTerminalTabIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "New AkiTTY Terminal Tab"
    public static let description = IntentDescription("Open a new tab in an AkiTTY window, inheriting the focused pane's directory. Creates a window when none is open. Does not run a command.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Window of", description: "A pane in the window that should receive the new tab.") var terminal: TerminalEntity?
    public static var parameterSummary: some ParameterSummary { Summary("New tab in \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let window: TerminalWindow
        if let terminal { window = try app.resolveIntentTerminal(terminal.id).0; try window.newTab() }
        else if let existing = app.intentWindow() { window = existing; try window.newTab() }
        // A new window already opens with its first tab; adding another would leave two.
        else { window = try app.createTerminalWindow() }
        try app.showIntentWindow(window)
        guard let pane = window.selectedPane else { throw AkittyError.core("The new tab is unavailable.") }
        return .result(value: try app.intentEntity(for: pane))
    }
}

public struct SplitTerminalPaneIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Split AkiTTY Terminal Pane"
    public static let description = IntentDescription("Split the terminal pane into a second pane in the same tab. A tab holds at most eight panes. Does not run a command.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Pane", description: "The open pane to split. The active pane of the key window is used when omitted.") var terminal: TerminalEntity?
    public static var parameterSummary: some ParameterSummary { Summary("Split \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let resolved: (TerminalWindow, TerminalView)
        if let terminal {
            resolved = try app.resolveIntentTerminal(terminal.id)
        } else {
            // Siri's own UI may hold key focus, so fall back to the window a paneless action would use.
            guard let window = app.intentWindow(), let active = window.active else {
                throw AkittyError.core("Open an AkiTTY terminal first.")
            }
            resolved = (window, active)
        }
        let pane = try resolved.0.splitPane(containing: resolved.1)
        try app.showIntentWindow(resolved.0)
        return .result(value: try app.intentEntity(for: pane))
    }
}

public struct ShowQuickTerminalIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Show AkiTTY Quick Terminal"
    public static let description = IntentDescription("Show the persistent quick terminal. Repeated requests keep it visible and do not hide it.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        try AkittyApplication.intentApplication().showQuickTerminal()
        return .result()
    }
}

public struct ShowAgentOverviewIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Show AkiTTY Agent Overview"
    public static let description = IntentDescription("Show reported agent activity and terminal input ownership across AkiTTY windows and panes. Reports are not verified results.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        try AkittyApplication.intentApplication().showAgentOverview(nil)
        NSApp.activate(ignoringOtherApps: true)
        return .result()
    }
}

public struct ListTerminalsIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "List AkiTTY Terminals"
    public static let description = IntentDescription("Find currently open AkiTTY terminal panes and their reported status. Returns current pane references for subsequent actions, without terminal output or command history. Runs without bringing AkiTTY forward.")
    // Read-only: bounded metadata only, so it can answer without a foreground UI.
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<[TerminalEntity]> & ProvidesDialog {
        try Task.checkCancellation()
        let entities = try AkittyApplication.intentApplication().terminalEntities()
        return .result(value: entities, dialog: "\(TerminalSpeech.list(entities))")
    }
}

public struct GetTerminalStatusIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Get AkiTTY Terminal Status"
    public static let description = IntentDescription("Read a current terminal pane's reported activity, host input ownership, and shell-reported readiness. Refreshes the pane reference before responding. Program reports do not verify completion. Does not read terminal output or execute commands. Runs without bringing AkiTTY forward.")
    // Read-only: one non-consuming core read, no window or approval UI.
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Terminal", description: "The currently open terminal pane to inspect, including a pane referenced from onscreen context.") var terminal: TerminalEntity
    public static var parameterSummary: some ParameterSummary { Summary("Get status of \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> & ProvidesDialog {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let (_, view) = try app.resolveIntentTerminal(terminal.id)
        // Read the core now rather than repeat a previously returned entity or wait for the UI's
        // asynchronous refresh. shell_state does not consume the bell or clipboard events a snapshot would.
        let entity = try app.intentEntity(for: view)
        return .result(value: entity, dialog: "\(entity.summary)")
    }
}

public struct FocusTerminalIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Focus AkiTTY Terminal"
    public static let description = IntentDescription("Bring an existing AkiTTY terminal pane to the front, including panes in background tabs or the hidden quick terminal.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Terminal", description: "The currently open terminal pane to focus.") var terminal: TerminalEntity
    public static var parameterSummary: some ParameterSummary { Summary("Focus \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        try AkittyApplication.intentApplication().focusIntentTerminal(terminal.id)
        return .result()
    }
}

public struct RequestCommandIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Request AkiTTY Command"
    public static let description = IntentDescription("Request one shell command in a chosen terminal. Always shows the exact command and target in AkiTTY for human approval. Requires an idle integrated shell. Dispatch does not establish completion; never retry an uncertain dispatch automatically. Does not send a task to a coding agent.")
    public static var supportedModes: IntentModes { .foreground(.immediate) }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Terminal", description: "The currently open terminal pane whose idle integrated shell should receive the approved command.") var terminal: TerminalEntity
    @Parameter(title: "Command", description: "One exact shell command, at most 4096 UTF-8 bytes, without line breaks or invisible control characters. The person must approve it in AkiTTY.", requestValueDialog: "What command should AkiTTY request?") var command: String
    public static var parameterSummary: some ParameterSummary { Summary("Request \(\.$command) in \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ProvidesDialog {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        // A malformed shortcut must not switch tabs or expose a hidden quick terminal.
        try AgentCommandHost.validateCommand(command)
        let view = try app.focusIntentTerminal(terminal.id)
        try await app.requestSiriCommand(command, in: view)
        return .result(dialog: "Command dispatched after approval. Review the terminal for results, then reclaim terminal control. Completion has not been verified.")
    }
}


public struct ReclaimTerminalControlIntent: AppIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Reclaim AkiTTY Terminal Control"
    public static let description = IntentDescription("Return a terminal pane's input to the person, revoking an agent's input lease and any unused command authorization. Use only when the person asks. Does not stop a running process, send input, or undo changes. Runs without bringing AkiTTY forward.")
    // Only ever lowers what an agent may do, and shows no window or approval UI.
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Terminal", description: "The currently open terminal pane whose input should return to the person.") var terminal: TerminalEntity
    public static var parameterSummary: some ParameterSummary { Summary("Reclaim control of \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> & ProvidesDialog {
        try Task.checkCancellation()
        let app = try AkittyApplication.intentApplication()
        let (_, view) = try app.resolveIntentTerminal(terminal.id)
        try view.session.reclaimControl()
        view.poll()
        let entity = try app.intentEntity(for: view)
        return .result(value: entity, dialog: "\(entity.inputOwnership). Running processes were not stopped.")
    }
}

public struct WaitForTerminalIdleIntent: AppIntent {
    public init() {}
    /// Below the time the system allows a background action, so a longer wait repeats the action.
    static let timeoutRange = 1...25
    static let interval: Duration = .milliseconds(200)
    public static let title: LocalizedStringResource = "Wait for AkiTTY Terminal"
    public static let description = IntentDescription("Wait up to 25 seconds for a terminal pane's integrated shell to report an idle prompt or exit, then return its current status. Repeat the action for a longer wait. An idle prompt does not verify that a command succeeded. Does not read terminal output or send input. Runs without bringing AkiTTY forward.")
    public static var supportedModes: IntentModes { .background }
    public static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Terminal", description: "The currently open terminal pane to wait for.") var terminal: TerminalEntity
    @Parameter(title: "Timeout", description: "How many seconds to wait, from 1 to 25.", default: 20, inclusiveRange: (1, 25)) var timeout: Int
    public static var parameterSummary: some ParameterSummary { Summary("Wait up to \(\.$timeout) seconds for \(\.$terminal)") }
    @MainActor public func perform() async throws -> some IntentResult & ReturnsValue<TerminalEntity> & ProvidesDialog {
        let app = try AkittyApplication.intentApplication()
        let seconds = min(max(timeout, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound)
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            // Resolve again each time: a closed pane must end the wait instead of matching a reused position.
            let entity = try app.intentEntity(for: try app.resolveIntentTerminal(terminal.id).1)
            if entity.readiness == .idle || entity.readiness == .exited || ContinuousClock.now >= deadline {
                return .result(value: entity, dialog: "\(entity.shellReadiness). Completion has not been verified.")
            }
            try await Task.sleep(for: Self.interval)
        }
    }
}

// Siri in macOS 27.3 can choose these actions as tools. Every tool still requires local
// device authentication, and Request Command still needs the person's approval in AkiTTY.
// Reclaiming is left out: it has no confirmation, and a wrong choice would revoke an
// agent's lease in the background. The app requires 27.3; the annotations keep scripts/check-macos-target.sh buildable.
@available(macOS 27.3, *) extension NewTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension OpenFolderInTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension NewTerminalTabIntent: ToolIntent {}
@available(macOS 27.3, *) extension SplitTerminalPaneIntent: ToolIntent {}
@available(macOS 27.3, *) extension ShowQuickTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension ShowAgentOverviewIntent: ToolIntent {}
@available(macOS 27.3, *) extension ListTerminalsIntent: ToolIntent {}
@available(macOS 27.3, *) extension GetTerminalStatusIntent: ToolIntent {}
@available(macOS 27.3, *) extension FocusTerminalIntent: ToolIntent {}
@available(macOS 27.3, *) extension RequestCommandIntent: ToolIntent {}
@available(macOS 27.3, *) extension WaitForTerminalIdleIntent: ToolIntent {}
