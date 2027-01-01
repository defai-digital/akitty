// A separate bundle links the testable AkittyKit. No saved windows,
// default user shell, updates, or local agent listener should start in this host.
import AppKit
import AppIntents
import Darwin
@testable import AkittyKit

@MainActor private final class IntentHost: NSObject, NSApplicationDelegate {
    private var retained: AkittyApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = Bundle.main.bundleURL.deletingLastPathComponent()
        let interrupt = CommandLine.arguments.contains("--interrupt-host")
        let previous = root.appendingPathComponent("previous/akitty-workspace")
        let upgrade = FileManager.default.fileExists(atPath: previous.path)
        // Old relay and daemon for setup, current relay for recovery.
        let helper = upgrade && interrupt ? previous : root.appendingPathComponent("akitty-workspace")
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
                if CommandLine.arguments.dropFirst().first == "--remount-host" {
                    guard CommandLine.arguments.count == 5, let rounds = Int(CommandLine.arguments[2]),
                          let hold = Int(CommandLine.arguments[3]), let daemon = Int32(CommandLine.arguments[4]),
                          (1...2000).contains(rounds), hold == 0 || (2...600).contains(hold),
                          rounds * hold <= 259200, daemon > 1 else { exit(2) }
                    try IntentHostChecks.configure(root, timeout: rounds * (hold + 70) + 60)
                    try await WorkspaceRemount.run(app, root: root, daemon: daemon, rounds: rounds, hold: hold)
                    exit(0)
                }
                if CommandLine.arguments.dropFirst().first == "--recovery-host" {
                    guard CommandLine.arguments.count == 4, let round = Int(CommandLine.arguments[2]),
                          (1...101).contains(round), ["interrupt", "finish"].contains(CommandLine.arguments[3]) else { exit(2) }
                    try IntentHostChecks.configure(root)
                    try await WorkspaceRecovery.run(app, root: root, round: round, finish: CommandLine.arguments[3] == "finish")
                    exit(0)
                }
                if CommandLine.arguments.dropFirst().first == "--soak-muse" {
                    guard CommandLine.arguments.count == 3, let seconds = Int(CommandLine.arguments[2]),
                          (10...259_200).contains(seconds), seconds.isMultiple(of: 10) else { exit(2) }
                    try IntentHostChecks.configure(root, timeout: seconds + 240)
                    try await WorkspaceIntentSoak.run(app, root: root, seconds: seconds)
                    try IntentHostChecks.checkPreferences()
                    exit(0)
                }
                let checking = CommandLine.arguments.contains("--check-host")
                if CommandLine.arguments.contains("--interrupt-reviews") {
                    try IntentHostChecks.configure(root)
                    try await IntentHostChecks.interruptReviews(app, root: root)
                }
                if CommandLine.arguments.contains("--check-relaunch") {
                    try IntentHostChecks.configure(root)
                    try await IntentHostChecks.checkRelaunch(app, root: root)
                    try IntentHostChecks.checkPreferences()
                    print("Relaunch verified read-only summaries, expired references and fresh approval.")
                    exit(0)
                }
                if CommandLine.arguments.contains("--check-recovery") {
                    try IntentHostChecks.configure(root)
                    try await IntentHostChecks.recover(app, root: root, legacy: upgrade)
                    try IntentHostChecks.checkPreferences()
                    print(upgrade ? "Attach recovered the v2.7.3 shell and detached output through the current relay." :
                          "Attach recovered both tabs, the split, detached output and all three shells after abrupt host exit.")
                    exit(0)
                }
                if checking || interrupt { try IntentHostChecks.configure(root) }
                if !interrupt {
                    let ordinary = try app.createTerminalWindow(headless: true)
                    ordinary.window?.orderOut(nil)
                }
                var preferences = TerminalPreferences()
                preferences.shell = "/bin/sh"
                let opening = try await client.open(WorkspaceTarget(host: nil, name: "intent-test"),
                                                    create: true, directory: root.path, instance: nil,
                                                    allowRequests: false, preferences: preferences)
                let workspace = try app.showWorkspaceTerminal(opening)
                if interrupt {
                    try await IntentHostChecks.prepareInterruption(app, workspace: workspace, root: root, legacy: upgrade)
                    try IntentHostChecks.checkPreferences()
                    // Exit only this disposable test host. The OS drops the
                    // writer socket without any window or application cleanup.
                    Darwin._exit(0)
                }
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
                let wait = WaitForTerminalIdleIntent(); wait.terminal = terminal; wait.timeout = 1
                let reclaim = ReclaimTerminalControlIntent(); reclaim.terminal = terminal
                guard try await wait.perform().value?.readiness == .unknown,
                      try await reclaim.perform().value?.inputOwner == .human else {
                    throw AkittyError.core("Waiting without shell integration must report Unknown, and reclaiming must leave human control.")
                }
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
                    print("App Intents fixture passed all 16 actions in process.")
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
