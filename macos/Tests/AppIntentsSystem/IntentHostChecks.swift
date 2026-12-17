// Compiled into the opt-in fixture only. These checks exercise perform() and
// AppKit in the test process, independently of Apple's system UI test runner.
import AppKit
import AppIntents
@testable import AkittyKit

@MainActor enum IntentHostChecks {
    private struct GuideMetadata: Decodable {
        struct Title: Decodable { let key: String }
        struct Action: Decodable { let title: Title }
        struct Shortcut: Decodable {
            let actionIdentifier: String
            let phraseTemplates: [Title]
        }
        let actions: [String: Action]
        let autoShortcuts: [Shortcut]
    }

    private static func checkGuide() throws {
        let file = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Metadata.appintents/extract.actionsdata")
        let metadata = try JSONDecoder().decode(GuideMetadata.self, from: Data(contentsOf: file))
        let entries = ShortcutGuideEntry.terminals + ShortcutGuideEntry.workspaces
        guard Set(entries.map(\.id)) == Set(metadata.actions.keys),
              Set(ShortcutGuideEntry.terminals.map(\.id)) == Set(metadata.autoShortcuts.map(\.actionIdentifier)) else {
            throw AkittyError.core("The Shortcuts guide does not match the packaged action groups.")
        }
        for entry in entries where entry.title.key != metadata.actions[entry.id]?.title.key {
            throw AkittyError.core("The Shortcuts guide has an incorrect action title for \(entry.id).")
        }
        for entry in ShortcutGuideEntry.terminals {
            let shortcut = metadata.autoShortcuts.first { $0.actionIdentifier == entry.id }
            guard shortcut?.phraseTemplates.contains(where: {
                $0.key.replacingOccurrences(of: "${applicationName}", with: "AkiTTY") == entry.example
            }) == true else {
                throw AkittyError.core("The Shortcuts guide shows an untrained phrase for \(entry.id).")
            }
        }
    }

    static func configure(_ root: URL) throws {
        try checkGuide()
        let shell = root.appendingPathComponent("fixture-shell").path
        // Foundation can shorten /private/tmp to /tmp on this volume.
        guard root.path.range(of: #"^/(private/)?tmp/ak-intents\.[a-zA-Z0-9]{8}$"#, options: .regularExpression) != nil,
              root.resolvingSymlinksInPath().lastPathComponent == root.lastPathComponent else {
            throw AkittyError.core("Expected a private App Intents fixture at \(root.path).")
        }
        guard FileManager.default.isExecutableFile(atPath: shell) else { throw AkittyError.core("Missing fixture shell.") }
        var preferences = TerminalPreferences()
        preferences.shell = shell; preferences.directory = root.path; preferences.shellIntegration = false
        UserDefaults.standard.register(defaults: ["terminalPreferences": try JSONEncoder().encode(preferences)])
        let loaded = TerminalPreferences.load()
        guard loaded.shell == shell, loaded.directory == root.path, !loaded.shellIntegration else {
            throw AkittyError.core("The fixture shell is unavailable.")
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            FileHandle.standardError.write(Data("Timed out checking the App Intents host.\n".utf8))
            exit(1)
        }
    }

    static func run(_ app: AkittyApplication, root: URL, workspace: TerminalWindow,
                    original: WorkspacePaneEntity) async throws {
        defer {
            app.agentRequests.stop()
            app.agentOverview?.close()
            for window in app.windows {
                window.panes.forEach { $0.terminal.shutdown() }
                window.window?.close()
            }
        }
        try await reattach(app, workspace: workspace, original: original)

        guard let terminal = try await NewTerminalIntent().perform().value,
              terminal.paneLocation == "Window 2, Tab 1, Pane 1" else {
            throw AkittyError.core("New Terminal returned no entity.")
        }
        let (window, view) = try app.resolveIntentTerminal(terminal.id)
        let byLocation = try await TerminalEntityQuery().entities(matching: terminal.paneLocation)
        guard byLocation.map(\.id) == [terminal.id] else {
            throw AkittyError.core("The pane's displayed location did not resolve to the new terminal.")
        }
        let status = GetTerminalStatusIntent()
        status.terminal = terminal
        guard try await status.perform().value?.id == terminal.id else {
            throw AkittyError.core("Terminal Status did not resolve the new terminal.")
        }
        let tab = NewTerminalTabIntent()
        tab.terminal = terminal
        guard let other = try await tab.perform().value, other.id != terminal.id,
              other.paneLocation == "Window 2, Tab 2, Pane 1",
              window.tabs.numberOfTabViewItems == 2,
              window.selectedPane === (try app.resolveIntentTerminal(other.id)).1 else {
            throw AkittyError.core("New Tab did not return a new pane.")
        }
        // The approval must show the first pane even though the second tab is active.
        try await request(app, terminal: terminal, view: view, root: root)
        guard window.selectedPane === view else { throw AkittyError.core("The request left the wrong tab selected.") }

        let split = SplitTerminalPaneIntent()
        split.terminal = other
        guard let third = try await split.perform().value, window.panes.count == 3,
              third.paneLocation == "Window 2, Tab 2, Pane 2",
              let selected = window.tabs.selectedTabViewItem?.view as? NSSplitView,
              selected.arrangedSubviews.compactMap({ ($0 as? TerminalPane)?.terminal }).map(app.intentID(for:)) == [other.id, third.id],
              Set([terminal.id, other.id, third.id]).count == 3 else {
            throw AkittyError.core("Split Pane did not split the requested tab.")
        }
        let focus = FocusTerminalIntent()
        focus.terminal = terminal
        _ = try await focus.perform()
        guard window.active === view, window.selectedPane === view, window.window?.isVisible == true else {
            throw AkittyError.core("Focus Terminal did not show the requested tab.")
        }

        let directory = root.appendingPathComponent("Folder with spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let folder = OpenFolderInTerminalIntent()
        folder.folder = IntentFile(fileURL: directory)
        guard let opened = try await folder.perform().value,
              try app.resolveIntentTerminal(opened.id).0.directory == directory.standardizedFileURL.path else {
            throw AkittyError.core("Open Folder did not preserve the selected path.")
        }
        let previous = app.windows
        _ = try await ShowQuickTerminalIntent().perform()
        guard let quick = app.windows.first(where: { candidate in !previous.contains { $0 === candidate } }),
              quick.window?.isVisible == true else { throw AkittyError.core("Quick Terminal was not shown.") }
        _ = try await ShowQuickTerminalIntent().perform()
        guard app.windows.count == previous.count + 1, quick.window?.isVisible == true,
              try app.terminalEntities().last?.paneLocation == "Quick Terminal, Tab 1, Pane 1" else {
            throw AkittyError.core("Quick Terminal was not reused.")
        }
        _ = try await ShowAgentOverviewIntent().perform()
        guard app.agentOverview?.window?.isVisible == true, !app.agentRequests.enabled else {
            throw AkittyError.core("Agent Overview was unavailable or the agent listener started.")
        }
    }

    private static func wait(_ label: String, until ready: () throws -> Bool) async throws {
        for _ in 0..<500 {
            if try ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AkittyError.core("Timed out waiting for \(label).")
    }

    private static func request(_ app: AkittyApplication, terminal: TerminalEntity, view: TerminalView, root: URL) async throws {
        // NSTabView removes the inactive tab's view from its window.
        guard let window = try app.resolveIntentTerminal(terminal.id).0.window,
              app.agentRequests.store.directory == root.appendingPathComponent("events"),
              !app.agentRequests.enabled else { throw AkittyError.core("Expected a private approval service.") }
        try view.session.input("source '\(root.path)/akitty.zsh'\r")
        try await wait("integrated prompt") { try view.session.snapshot()?.shell?.ready == true }
        let proof = root.appendingPathComponent("intent-result")
        app.agentRequests.cooldownInterval = 0
        enum Decision { case deny, cancel, allow }
        for decision in [Decision.deny, .cancel, .allow] {
            let intent = RequestCommandIntent()
            intent.terminal = terminal
            intent.command = "printf x >> '\(proof.path)'"
            let pending = Task { @MainActor in _ = try await intent.perform() }
            defer { pending.cancel() }
            try await wait("the approval sheet") { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet, sheet.defaultButtonCell?.title == "Deny",
                  try app.resolveIntentTerminal(terminal.id).0.selectedPane === view,
                  !FileManager.default.fileExists(atPath: proof.path) else {
                throw AkittyError.core("Command approval did not default to denial.")
            }
            switch decision {
            case .deny, .cancel:
                if decision == .cancel { pending.cancel() }
                else { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
                do { try await pending.value; throw AkittyError.core("An unapproved command succeeded.") }
                catch is CancellationError where decision == .cancel {}
                catch let error as AgentRequests.RequestFailure where decision == .deny && error.code == "denied" {}
                try await wait("the request to close") { window.attachedSheet == nil && !app.agentRequests.hasActiveRequest }
                guard !FileManager.default.fileExists(atPath: proof.path),
                      try view.session.snapshot()?.control?.owner == "human" else {
                    throw AkittyError.core("An unapproved command ran or changed input ownership.")
                }
            case .allow:
                window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                try await pending.value
                try await wait("the private command result") { (try? Data(contentsOf: proof)) == Data("x".utf8) }
                guard let control = try view.session.snapshot()?.control, control.agent,
                      control.owner == AgentRequests.Origin.siri.actor else { throw AkittyError.core("Missing Shortcuts input lease.") }
                try view.session.reclaimControl()
                guard try view.session.snapshot()?.control?.owner == "human",
                      try Data(contentsOf: proof) == Data("x".utf8) else { throw AkittyError.core("Reclaim or dispatch failed.") }
            }
        }
    }

    private static func reattach(_ app: AkittyApplication, workspace: TerminalWindow,
                                 original: WorkspacePaneEntity) async throws {
        workspace.window?.close()
        var detached = false
        for _ in 0..<200 {
            if try await app.workspaceClient.list(host: nil).first?.attached == false { detached = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard detached else { throw AkittyError.core("Timed out detaching the original workspace.") }
        let picker = Picker()
        let timer = Timer(timeInterval: 0.03, repeats: true) { _ in MainActor.assumeIsolated { picker.respond() } }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let result: [WorkspacePaneEntity]?
        do { result = try await AttachWorkspaceIntent().perform().value }
        catch is CancellationError {
            throw AkittyError.core("Workspace attachment cancelled after \(picker.step) confirmations. \(picker.failure)")
        }
        timer.invalidate()
        guard picker.step == 2, result?.count == 1, let pane = result?.first, pane.id != original.id, pane.name == original.name,
              try await WorkspacePaneEntityQuery().entities(for: [original.id]).isEmpty else {
            throw AkittyError.core("Attach did not renew workspace pane references.")
        }
        let focus = FocusWorkspacePaneIntent()
        focus.pane = pane
        _ = try await focus.perform()
        let (window, view, _) = try app.resolveWorkspaceIntent(pane.id)
        guard window.active === view, !view.session.acceptsLocalAgentRequests else {
            throw AkittyError.core("Unexpected workspace focus or permissions.")
        }
        let session = view.session
        _ = try await Task.detached { try session.endWorkspace() }.value
        window.window?.close()
        guard app.workspaceEntities().isEmpty, try app.terminalEntities().count == 1 else {
            throw AkittyError.core("Ending a workspace changed the ordinary terminal list.")
        }
    }

    @MainActor private final class Picker {
        var step = 0
        var failure = ""
        private weak var responded: NSWindow?
        func respond() {
            // stopModal can return before AppKit has finished closing the panel.
            guard let modal = NSApp.modalWindow, modal !== responded, let content = modal.contentView else { return }
            responded = modal
            func find(_ id: String, _ view: NSView) -> NSView? {
                if view.accessibilityIdentifier() == id { return view }
                for child in view.subviews {
                    if let result = find(id, child) { return result }
                }
                return nil
            }
            switch (step, modal.identifier?.rawValue) {
            case (0, "workspace-host-dialog"):
                guard (find("workspace-host", content) as? NSTextField)?.stringValue == "" else {
                    failure = "Expected an empty host field."; NSApp.abortModal(); return
                }
            case (1, "workspace-picker-dialog"):
                guard let picker = find("workspace-picker", content) as? NSPopUpButton, picker.numberOfItems == 1,
                      picker.titleOfSelectedItem?.contains("intent-test") == true,
                      find("workspace-local-approval", content) == nil else {
                    failure = "Unexpected workspace picker contents."; NSApp.abortModal(); return
                }
            default: failure = "Unexpected modal window."; NSApp.abortModal(); return
            }
            step += 1
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
    }
}
