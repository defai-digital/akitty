import AppKit
import UniformTypeIdentifiers

/// One attachment, aggregated across its remaining panes. Keep this a
/// closed schema. No titles, paths, host names, IDs or error strings.
struct WorkspaceDiagnostics: Encodable {
    enum Transport: String, Encodable { case local, ssh }
    let schema = 1
    let transport: Transport
    let tabs: Int
    let panes: Int
    let paneLimit: Int
    let displayStates: [String: Int]
    let softwareFallbacks: Int
    let totals: WorkspaceCounters

    @MainActor init?(window: TerminalWindow) {
        guard let target = window.workspace else { return nil }
        let views = window.panes.map(\.terminal)
        let states = views.compactMap(\.workspaceDisplayState)
        guard (1...WorkspaceLayout.limit).contains(views.count), states.count == views.count else { return nil }
        transport = target.host == nil ? .local : .ssh
        tabs = window.tabs.numberOfTabViewItems
        panes = views.count
        paneLimit = views.first?.session.workspacePane?.attachment.paneLimit ?? 1
        guard panes <= paneLimit else { return nil }
        displayStates = Dictionary(grouping: states, by: \.rawValue).mapValues(\.count)
        softwareFallbacks = views.count { $0.health.failure != nil }
        totals = views.reduce(into: WorkspaceCounters()) { $0.include($1.workspaceCounters) }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

extension AkittyApplication {
    @objc func exportWorkspaceDiagnostics(_ sender: Any?) {
        guard let controller = NSApp.keyWindow?.windowController as? TerminalWindow,
              controller.allowsWorkspaceAction, let window = controller.window,
              let report = WorkspaceDiagnostics(window: controller) else { return }
        let panel = NSSavePanel()
        panel.title = "Export Workspace Diagnostics"
        panel.message = "Save local or SSH mode, tab and pane counts, display states and update counters. Names, host addresses, commands and terminal contents are excluded."
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "akitty-workspace-diagnostics.json"
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached(priority: .utility) {
                        try report.encoded().write(to: url, options: .atomic)
                    }.value
                } catch { NSAlert(error: error).runModal() }
            }
        }
    }
}
