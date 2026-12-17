// A separate bundle links the actual debug AkittyKit. No saved windows,
// default user shell, updates, or local agent listener should start in this host.
import AppKit
import AppIntents
@testable import AkittyKit

@MainActor private final class IntentHost: NSObject, NSApplicationDelegate {
    private var retained: AkittyApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = Bundle.main.bundleURL.deletingLastPathComponent()
        let helper = root.appendingPathComponent("akitty-workspace")
        let socket = root.appendingPathComponent("runtime/session.sock")
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("com.defai.akitty.tests.host-"),
              id == ProcessInfo.processInfo.environment["AKITTY_TEST_FIXTURE_ID"],
              FileManager.default.fileExists(atPath: socket.path) else { exit(2) }
        let client = WorkspaceClient(helper: helper, environment: [
            "AKITTY_WORKSPACE_DIR": socket.deletingLastPathComponent().path,
            "HOME": root.path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin",
        ])
        let app = AkittyApplication(workspaceClient: client,
                                    eventStore: AgentEventStore(directory: root.appendingPathComponent("events")))
        retained = app
        NSApp.delegate = app
        Task {
            do {
                let checking = CommandLine.arguments.contains("--check-host")
                if CommandLine.arguments.contains("--check-relaunch") {
                    try IntentHostChecks.configure(root)
                    try await IntentHostChecks.checkRelaunch(app, root: root)
                    try IntentHostChecks.checkPreferences()
                    print("Relaunch verified read-only summaries, expired references and fresh approval.")
                    exit(0)
                }
                if checking { try IntentHostChecks.configure(root) }
                let ordinary = try app.createTerminalWindow(headless: true)
                ordinary.window?.orderOut(nil)
                var preferences = TerminalPreferences()
                preferences.shell = "/bin/sh"
                let opening = try await client.open(WorkspaceTarget(host: nil, name: "intent-test"),
                                                    create: true, directory: root.path, instance: nil,
                                                    allowRequests: false, preferences: preferences)
                let workspace = try app.showWorkspaceTerminal(opening)
                workspace.window?.orderOut(nil)
                let listed = try await ListWorkspacePanesIntent().perform()
                let terminals = try await ListTerminalsIntent().perform()
                guard let pane = listed.value?.first, listed.value?.count == 1,
                      let terminal = terminals.value?.first, terminals.value?.count == 1,
                      pane.name == "intent-test · Pane 1", pane.connection == "This Mac" else {
                    throw AkittyError.core("Fixture returned unexpected pane references.")
                }
                let localStatus = GetTerminalStatusIntent()
                localStatus.terminal = terminal
                guard try await localStatus.perform().value?.inputOwnership == "Human-controlled input",
                      try await TerminalEntityQuery().entities(matching: terminal.name).map(\.id) == [terminal.id],
                      try await WorkspacePaneEntityQuery().entities(matching: "intent-test").map(\.id) == [pane.id] else {
                    throw AkittyError.core("Unexpected terminal status or entity query result.")
                }
                let status = GetWorkspacePaneStatusIntent()
                status.pane = pane
                guard try await status.perform().value?.id == pane.id else {
                    throw AkittyError.core("Workspace status returned a different pane.")
                }
                if checking {
                    try await IntentHostChecks.run(app, root: root, workspace: workspace, original: pane, initial: terminal)
                    try IntentHostChecks.checkPreferences()
                    print("App Intents fixture passed all 14 actions in process.")
                    exit(0)
                }
                try Data(id.utf8).write(to: root.appendingPathComponent("ready"), options: .atomic)
            } catch {
                FileHandle.standardError.write(Data("App Intents fixture failed: \(error)\n".utf8))
                exit(1)
            }
        }
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let host = IntentHost()
    application.delegate = host
    withExtendedLifetime(host) { application.run() }
}
