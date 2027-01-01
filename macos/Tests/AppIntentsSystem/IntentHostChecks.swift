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
        let entries = ShortcutGuideEntry.terminals + ShortcutGuideEntry.automation + ShortcutGuideEntry.workspaces
        guard Set(entries.map(\.id)) == Set(metadata.actions.keys),
              Set(ShortcutGuideEntry.terminals.map(\.id)) == Set(metadata.autoShortcuts.map(\.actionIdentifier)) else {
            throw AkittyError.core("The Shortcuts guide does not match the packaged action groups.")
        }
        for entry in entries where entry.title.key != metadata.actions[entry.id]?.title.key {
            throw AkittyError.core("The Shortcuts guide has an incorrect action title for \(entry.id).")
        }
        for entry in ShortcutGuideEntry.terminals + [ShortcutGuideEntry.alternateList] {
            let shortcut = metadata.autoShortcuts.first { $0.actionIdentifier == entry.id }
            guard shortcut?.phraseTemplates.contains(where: {
                $0.key.replacingOccurrences(of: "${applicationName}", with: "AkiTTY") == entry.example
            }) == true else {
                throw AkittyError.core("The Shortcuts guide shows an untrained phrase for \(entry.id).")
            }
        }
    }

    static func configure(_ root: URL, timeout: Int = 60) throws {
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
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) {
            FileHandle.standardError.write(Data("Timed out checking the App Intents host.\n".utf8))
            exit(1)
        }
    }

    private struct PreviousPanes: Codable {
        let initial, target, workspace: String
    }

    static func checkPreferences() throws {
        guard let id = Bundle.main.bundleIdentifier, id.hasPrefix("com.defai.akitty.tests.host-"),
              UserDefaults.standard.persistentDomain(forName: id)?["terminalPreferences"] == nil else {
            throw AkittyError.core("The test host must use in-memory terminal preferences.")
        }
    }

    /// This disposable app never has AkiTTY's Developer ID. A request for
    /// reviews must fail explicitly, without creating terminal-only shells.
    private static func checkUnverifiedReview(_ app: AkittyApplication, root: URL,
                                              workspace: TerminalWindow) async throws {
        try await waitForLayout(workspace, count: 1)
        guard let view = workspace.active, !view.session.acceptsLocalAgentRequests else {
            throw AkittyError.core("Expected one terminal-only workspace.")
        }
        let pid = try await shellPID(view, marker: "before-check=", command: "printf '\\nbefore-check=%d!\\n' \"$$\"")
        var prefs = TerminalPreferences()
        prefs.shell = "/bin/zsh"; prefs.shellIntegration = true
        let client = app.workspaceClient
        let expected: String
        switch ProcessInfo.processInfo.environment["AKITTY_TEST_FIXTURE_CONFIG"] {
        case "release": expected = "Cannot verify the local workspace daemon against the bundled helper."
        case "debug": expected = "Local workspace approval requires the signed AkiTTY app."
        default: throw AkittyError.core("Missing fixture build configuration.")
        }
        let terminals = try app.terminalEntities().map(\.id)
        let panes = app.workspaceEntities().map(\.id)
        func checkInventory() async throws {
            let items = try await client.list(host: nil)
            guard items.count == 1, let item = items.first, item.name == "intent-test",
                  item.attached, !item.exited, item.pane_count == 1, item.approval_instance == nil,
                  app.windows.count == 2, try app.terminalEntities().map(\.id) == terminals,
                  app.workspaceEntities().map(\.id) == panes, !app.agentRequests.enabled else {
                throw AkittyError.core("A refused review changed the window or workspace list.")
            }
        }
        try await checkInventory()
        for starter: WorkspaceStarter? in [nil, .five] {
            do {
                _ = try await client.open(WorkspaceTarget(host: nil, name: "review-check"), create: true,
                                          directory: root.path, instance: nil, allowRequests: true,
                                          preferences: prefs, starter: starter)
                throw AkittyError.core("An unverified host opened a workspace with reviews requested.")
            } catch let error where error.localizedDescription == expected {
                print("Review refusal for \(starter?.count ?? 1) shell(s): \(error.localizedDescription)")
            }
            try await checkInventory()
        }
        guard workspace.active === view, !view.session.acceptsLocalAgentRequests,
              try await shellPID(view, marker: "after-check=", command: "printf '\\nafter-check=%d!\\n' \"$$\"") == pid else {
            throw AkittyError.core("The original shell or its review setting changed after a refusal.")
        }
        try await checkInventory()
    }

    static func run(_ app: AkittyApplication, root: URL, workspace: TerminalWindow,
                    original: WorkspacePaneEntity, initial: TerminalEntity) async throws {
        defer {
            app.agentRequests.stop()
            app.agentOverview?.close()
            for window in app.windows {
                window.panes.forEach { $0.terminal.shutdown() }
                window.window?.close()
            }
        }
        try await checkUnverifiedReview(app, root: root, workspace: workspace)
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
        let references = PreviousPanes(initial: initial.id, target: terminal.id, workspace: original.id)
        try JSONEncoder().encode(references).write(to: root.appendingPathComponent("prior-panes"), options: .withoutOverwriting)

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

    /// Leave one approved request and a second sheet on a different
    /// terminal. Both hold leases, but only one can have typed anything.
    static func interruptReviews(_ app: AkittyApplication, root: URL) async throws -> Never {
        let service = app.agentRequests
        guard service.store.directory == root.appendingPathComponent("events"), !service.enabled else {
            throw AkittyError.core("Expected private local review state.")
        }
        service.startRecording()
        service.archive.flush()
        guard service.archive.status == .on, service.archive.saved.map(\.outcome) == [.denied, .cancelled, .dispatched],
              !service.hasActiveRequest, app.windows.isEmpty else {
            throw AkittyError.core("Previous summaries did not load before interruption.")
        }
        let proof = root.appendingPathComponent("interrupted-result")
        let once = Data("x".utf8)
        func present() async throws -> (TerminalEntity, TerminalView, NSWindow, Task<Void, Error>) {
            guard let entity = try await NewTerminalIntent().perform().value else {
                throw AkittyError.core("Missing private test terminal.")
            }
            let (owner, view) = try app.resolveIntentTerminal(entity.id)
            guard let window = owner.window else { throw AkittyError.core("Missing test window.") }
            try view.session.input("source '\(root.path)/akitty.zsh'\r")
            try await wait("a fresh prompt for interruption") { try view.session.shellState().readyForAgentCommand }
            let intent = RequestCommandIntent()
            intent.terminal = entity
            intent.command = "printf x >> '\(proof.path)'"
            let pending = try await beginReview(intent, in: window, label: "interruption")
            guard window.attachedSheet?.defaultButtonCell?.title == "Deny", owner.selectedPane === view else {
                pending.cancel()
                throw AkittyError.core("Missing default denial before interruption.")
            }
            return (entity, view, window, pending)
        }
        let (first, leased, window, allowed) = try await present()
        guard let sheet = window.attachedSheet, !FileManager.default.fileExists(atPath: proof.path) else {
            throw AkittyError.core("Unexpected dispatch before approval.")
        }
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await allowed.value
        try await wait("one approved write before interruption") { (try? Data(contentsOf: proof)) == once }
        service.archive.flush()
        let (second, waiting, other, pending) = try await present()
        defer { pending.cancel() }
        guard first.id != second.id, window !== other, service.hasActiveRequest,
              try leased.session.snapshot()?.control?.owner == AgentRequests.Origin.siri.actor,
              try waiting.session.snapshot()?.control?.owner == AgentRequests.Origin.siri.actor,
              try waiting.session.shellState().readyForAgentCommand,
              service.historyRows().filter(\.pending).map(\.phase) == [.review],
              service.archive.saved.map(\.outcome) == [.denied, .cancelled, .dispatched, .dispatched],
              try Data(contentsOf: proof) == once else {
            throw AkittyError.core("Incorrect review or input state at interruption.")
        }
        try JSONEncoder().encode([first.id, second.id]).write(to: root.appendingPathComponent("interrupted-terminals"),
                                                             options: .withoutOverwriting)
        try checkPreferences()
        // Do not cancel the sheet, reclaim input or stop the service.
        Darwin._exit(0)
    }

    /// A fresh executable invocation starts with no windows and the same private
    /// history. Restoring a summary must not restore an approval or a pane.
    static func checkRelaunch(_ app: AkittyApplication, root: URL) async throws {
        let service = app.agentRequests
        guard service.store.directory == root.appendingPathComponent("events") else {
            throw AkittyError.core("Expected a private request history.")
        }
        service.startRecording()
        defer { service.stop() }
        service.archive.flush()
        let allowedKeys: Set<String> = ["id", "generation", "receivedMS", "target", "permission", "outcome", "method", "answer"]
        let saved = service.archive.saved
        let rows = service.historyRows()
        guard service.archive.status == .on, !service.enabled, !service.hasActiveRequest,
              !FileManager.default.fileExists(atPath: service.store.directory.appendingPathComponent("request-summaries.pending").path),
              saved.allSatisfy({ $0.target == .terminal && !$0.permission }),
              saved.map(\.outcome) == [.denied, .cancelled, .dispatched, .dispatched],
              saved.map(\.answer) == [.denied, nil, .allowed, .allowed],
              rows.map(\.key.generation) == saved.reversed().map(\.generation),
              let contents = try service.store.readRequestSummaries(),
              let file = try JSONSerialization.jsonObject(with: contents) as? [String: Any],
              Set(file.keys) == ["version", "entries"], let entries = file["entries"] as? [[String: Any]],
              entries.allSatisfy({ Set($0.keys).isSubset(of: allowedKeys) }),
              !String(decoding: contents, as: UTF8.self).contains("-result") else {
            throw AkittyError.core("The fixture did not recover the expected command summaries.")
        }
        for row in rows {
            guard row.archived, !row.pending, !row.canCheck, !row.canShow, !row.canCancel,
                  !service.showApproval(for: row.key), !(await service.checkWorkspaceReceipt(for: row.key)) else {
                throw AkittyError.core("An older summary was actionable after relaunch.")
            }
        }
        guard try await ListTerminalsIntent().perform().value?.isEmpty == true,
              try await ListWorkspacePanesIntent().perform().value?.isEmpty == true,
              app.windows.isEmpty else { throw AkittyError.core("Listing restored a pane.") }
        let old = try JSONDecoder().decode(PreviousPanes.self, from: Data(contentsOf: root.appendingPathComponent("prior-panes")))
        let interrupted = try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("interrupted-terminals")))
        defer {
            for window in app.windows {
                window.panes.forEach { $0.terminal.shutdown() }
                window.window?.close()
            }
        }
        _ = try app.createTerminalWindow(headless: true)
        guard let fresh = try await NewTerminalIntent().perform().value,
              interrupted.count == 2,
              try await TerminalEntityQuery().entities(for: [old.initial, old.target] + interrupted).isEmpty,
              try await WorkspacePaneEntityQuery().entities(for: [old.workspace]).isEmpty,
              (try? app.resolveIntentTerminal(old.target)) == nil else {
            throw AkittyError.core("An old pane reference survived relaunch.")
        }
        let view = try app.resolveIntentTerminal(fresh.id).1
        // The same command on a new integrated shell must ask again. Denying
        // it leaves the single write from the earlier process intact.
        try await request(app, terminal: fresh, view: view, root: root, afterRelaunch: true)
        service.archive.flush()
        struct StoredSummaries: Decodable {
            let version: Int
            let entries: [RequestSummary]
        }
        guard let updated = try service.store.readRequestSummaries() else {
            throw AkittyError.core("Missing summaries after a new review.")
        }
        let reopened = try JSONDecoder().decode(StoredSummaries.self, from: updated)
        guard reopened.version == 1, reopened.entries == service.archive.saved,
              Array(reopened.entries.dropLast()) == saved, let last = reopened.entries.last,
              last.outcome == .denied, last.answer == .denied,
              !saved.contains(where: { $0.generation == last.generation }) else {
            throw AkittyError.core("A new denial did not append to the previous summaries.")
        }
        service.archive.setSaving(false)
        service.archive.flush()
        let remaining = service.historyRows()
        guard service.archive.status == .off, remaining.map(\.phase) == [.denied],
              remaining.first?.archived == false, !service.enabled,
              try service.store.readRequestSummaries() == nil else {
            throw AkittyError.core("The fixture did not remove its old summaries.")
        }
        try await checkEditedPrompt(fresh, view: view, root: root, service: service)
    }

    // A shell can still report an idle prompt after the person has started
    // typing. The action must report the edit without exposing the draft.
    private static func checkEditedPrompt(_ fresh: TerminalEntity, view: TerminalView, root: URL,
                                          service: AgentRequests) async throws {
        try view.session.input("printf private-draft")
        let status = GetTerminalStatusIntent()
        status.terminal = fresh
        let listed = try await ListTerminalsIntent().perform().value?.first { $0.id == fresh.id }
        guard let changed = try await status.perform().value,
              changed.shellReadiness == "Input entered since the last prompt",
              listed?.shellReadiness == changed.shellReadiness,
              !changed.summary.contains("private-draft") else {
            throw AkittyError.core("Shortcuts did not report the edited prompt.")
        }
        let intent = RequestCommandIntent()
        intent.terminal = fresh
        intent.command = "printf unexpected"
        guard let window = view.window else { throw AkittyError.core("The draft pane is detached.") }
        do {
            let pending = try await beginReview(intent, in: window, label: "edited prompt")
            pending.cancel()
            throw AkittyError.core("A command review opened over an edited prompt.")
        } catch let error as AgentRequests.RequestFailure where error.code == "shell_not_ready" {}
        let shell = try view.session.shellState()
        guard shell.control?.owner == "human", shell.control?.prompt_edited == true,
              view.window?.attachedSheet == nil, !service.hasActiveRequest else {
            throw AkittyError.core("A refused command interrupted the draft.")
        }
        let draft = root.appendingPathComponent("draft-check")
        try view.session.input(" >> '\(draft.path)'\r")
        try await wait("the intact draft and a fresh prompt") {
            try view.session.shellState().readyForAgentCommand && (try? Data(contentsOf: draft)) == Data("private-draft".utf8)
        }
        guard try await status.perform().value?.shellReadiness == "Shell reports an idle prompt" else {
            throw AkittyError.core("Shortcuts did not report the new prompt.")
        }
        // The old prompt mark stays current until the shell starts the line. Waiting must
        // not accept it, even when the wait begins right after Return.
        let finished = root.appendingPathComponent("wait-check")
        try view.session.input("sleep 1; printf x > '\(finished.path)'\r")
        let pause = WaitForTerminalIdleIntent()
        pause.terminal = fresh; pause.timeout = 20
        guard try await pause.perform().value?.readiness == .idle,
              FileManager.default.fileExists(atPath: finished.path) else {
            throw AkittyError.core("The wait ended before the typed command finished.")
        }
    }

    // A refused request finishes without a sheet. Wait for either outcome
    // so an early shell or event-store error isn't reported as a UI timeout.
    private static func beginReview(_ intent: RequestCommandIntent, in window: NSWindow,
                                    label: String) async throws -> Task<Void, Error> {
        var completed = false
        let pending = Task { @MainActor in
            defer { completed = true }
            _ = try await intent.perform()
        }
        do {
            try await wait("the \(label) approval sheet") { window.attachedSheet != nil || completed }
            if completed {
                try await pending.value
                throw AkittyError.core("The \(label) request completed without a review.")
            }
            return pending
        } catch {
            pending.cancel()
            throw error
        }
    }

    private static func request(_ app: AkittyApplication, terminal: TerminalEntity, view: TerminalView,
                                root: URL, afterRelaunch: Bool = false) async throws {
        // NSTabView removes the inactive tab's view from its window.
        guard let window = try app.resolveIntentTerminal(terminal.id).0.window,
              app.agentRequests.store.directory == root.appendingPathComponent("events"),
              !app.agentRequests.enabled else { throw AkittyError.core("Expected a private approval service.") }
        let archive = app.agentRequests.archive
        if !afterRelaunch {
            archive.start()
            archive.flush()
            guard archive.status == .off else { throw AkittyError.core("Expected saving to start off.") }
            archive.setSaving(true)
            archive.flush()
        }
        guard archive.status == .on else { throw AkittyError.core("Could not enable private fixture summaries.") }
        try view.session.input("source '\(root.path)/akitty.zsh'\r")
        try await wait("an unedited integrated prompt") { try view.session.shellState().readyForAgentCommand }
        let proof = root.appendingPathComponent("intent-result")
        func unchanged() throws -> Bool {
            if afterRelaunch { return try Data(contentsOf: proof) == Data("x".utf8) }
            return !FileManager.default.fileExists(atPath: proof.path)
        }
        guard try unchanged(), try view.session.snapshot()?.control?.owner == "human" else {
            throw AkittyError.core("Expected a new shell under human control.")
        }
        app.agentRequests.cooldownInterval = 0
        enum Decision { case deny, cancel, allow }
        let decisions: [Decision] = afterRelaunch ? [.deny] : [.deny, .cancel, .allow]
        for decision in decisions {
            let intent = RequestCommandIntent()
            intent.terminal = terminal
            intent.command = "printf x >> '\(proof.path)'"
            let pending = try await beginReview(intent, in: window, label: String(describing: decision))
            defer { pending.cancel() }
            guard let sheet = window.attachedSheet, sheet.defaultButtonCell?.title == "Deny",
                  try app.resolveIntentTerminal(terminal.id).0.selectedPane === view,
                  try unchanged() else {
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
                guard try unchanged(),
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
        let result = try await attach(app, count: 1)
        guard let pane = result.first, pane.id != original.id, pane.name == original.name,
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
        try await waitForLayout(window, count: 1)
        let pid = try await shellPID(view, marker: "before-list=", command: "printf '\\nbefore-list=%d!\\n' \"$$\"")
        window.window?.close()
        let recovered = try await findLocalWorkspace(app, previous: pane.id)
        guard let current = recovered.active, !current.session.acceptsLocalAgentRequests,
              try await shellPID(current, marker: "after-list=", command: "printf '\\nafter-list=%d!\\n' \"$$\"") == pid else {
            throw AkittyError.core("Local Workspaces changed the original shell or enabled review.")
        }
        let session = current.session
        _ = try await Task.detached { try session.endWorkspace() }.value
        recovered.window?.close()
        guard app.workspaceEntities().isEmpty, try app.terminalEntities().count == 1 else {
            throw AkittyError.core("Ending a workspace changed the ordinary terminal list.")
        }
    }

    /// Only the private fixture selects a row. No App Intent invokes this
    /// action or supplies a destination for it.
    private static func findLocalWorkspace(_ app: AkittyApplication, previous: String) async throws -> TerminalWindow {
        for _ in 0..<200 {
            let list = try await app.workspaceClient.catalog(host: nil, existingLocalOnly: true)
            if list.entries.first?.attached == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        app.showAgentOverview(nil)
        guard let overview = app.agentOverview, let parent = overview.window, !app.choosingWorkspace,
              app.workspaceEntities().isEmpty else { throw AkittyError.core("Opening Overview attached a workspace.") }
        defer { overview.close() }
        overview.localWorkspacesButton.performClick(nil)
        try await wait("the local workspace list") { parent.attachedSheet != nil }
        guard let sheet = parent.attachedSheet, sheet.identifier?.rawValue == "workspace-picker-dialog",
              let content = sheet.contentView, sheet.defaultButtonCell?.title == "Attach",
              let popup = Picker.find("workspace-picker", content) as? NSPopUpButton, popup.numberOfItems == 1,
              popup.titleOfSelectedItem?.hasPrefix("intent-test · 1 pane · Detached") == true,
              Picker.find("workspace-local-approval", content) == nil else {
            throw AkittyError.core("Expected one detached local workspace with review off.")
        }
        parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await wait("the reattached local shell") { !app.choosingWorkspace && app.workspaceEntities().count == 1 }
        guard let pane = app.workspaceEntities().first, pane.id != previous, !app.agentRequests.enabled,
              try await WorkspacePaneEntityQuery().entities(for: [previous]).isEmpty else {
            throw AkittyError.core("Local Workspaces reused an old pane reference or started the request service.")
        }
        let window = try app.resolveWorkspaceIntent(pane.id).0
        try await waitForLayout(window, count: 1)
        return window
    }

    private struct InterruptedPane: Codable {
        let name, reference: String
        let pid: Int
    }

    private static func waitForLayout(_ window: TerminalWindow, count: Int, legacy: Bool = false) async throws {
        try await wait("a workspace with \(count) live panes") {
            guard !window.workspaceEditing, window.panes.count == count else { return false }
            window.window?.layoutIfNeeded()
            return window.panes.allSatisfy {
                let view = $0.terminal
                if view.snapshot == nil { view.poll() }
                return view.snapshot?.exited == false && view.hasWorkspaceUpdateSource == !legacy
                    && (view.session.workspacePane == nil) == legacy
            }
        }
    }

    /// A new marker on each side of the interruption distinguishes a live
    /// shell from its retained output. The fixture sends input, not the intent.
    private static func shellPID(_ view: TerminalView, marker: String, command: String) async throws -> Int {
        view.send(command + "\r")
        var pid: Int?
        try await wait("a new shell PID marker") {
            pid = view.snapshot?.lines.lazy.compactMap { line -> Int? in
                let text = line.trimmingCharacters(in: .whitespaces)
                // A snapshot can land between any two digits.
                guard text.hasPrefix(marker), text.hasSuffix("!") else { return nil }
                return Int(text.dropFirst(marker.count).dropLast())
            }.first
            return pid != nil
        }
        guard let pid, pid > 1 else { throw AkittyError.core("Missing workspace shell PID.") }
        return pid
    }

    static func prepareInterruption(_ app: AkittyApplication, workspace: TerminalWindow, root: URL, legacy: Bool) async throws {
        try await waitForLayout(workspace, count: 1, legacy: legacy)
        if !legacy {
            workspace.perform(.split)
            try await waitForLayout(workspace, count: 2)
            workspace.perform(.newTab)
            try await waitForLayout(workspace, count: 3)
        }
        let count = legacy ? 1 : 3
        guard let panes = try await ListWorkspacePanesIntent().perform().value, panes.count == count,
              legacy || workspace.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3]] else {
            throw AkittyError.core("Unexpected layout before host interruption.")
        }
        var records: [InterruptedPane] = []
        for pane in panes {
            let view = try app.resolveWorkspaceIntent(pane.id).1
            let pid = try await shellPID(view, marker: "prior-pid=", command: ". \"$HOME/detached-work\"")
            records.append(InterruptedPane(name: pane.name, reference: pane.id, pid: pid))
        }
        let entries = try await app.workspaceClient.list(host: nil)
        guard entries.count == 1, let current = entries.first, current.attached, !current.exited,
              current.pane_count == (legacy ? nil : count), Set(records.map(\.pid)).count == count,
              !FileManager.default.fileExists(atPath: root.appendingPathComponent("continue").path),
              !app.agentRequests.enabled else {
            throw AkittyError.core("Expected an active writer and a different shell for each pane.")
        }
        try JSONEncoder().encode(records).write(to: root.appendingPathComponent("interrupted"), options: .withoutOverwriting)
    }

    static func recover(_ app: AkittyApplication, root: URL, legacy: Bool) async throws {
        let old = try JSONDecoder().decode([InterruptedPane].self, from: Data(contentsOf: root.appendingPathComponent("interrupted")))
        let count = legacy ? 1 : 3
        guard old.count == count, try await ListWorkspacePanesIntent().perform().value?.isEmpty == true, app.windows.isEmpty else {
            throw AkittyError.core("Listing should not attach a detached workspace.")
        }
        try await wait("detached jobs before attachment") {
            old.allSatisfy { item in
                (try? Data(contentsOf: root.appendingPathComponent("done-\(item.pid)"))) == Data("x".utf8)
            }
        }
        let panes = try await attach(app, count: count, legacy: legacy)
        guard let first = panes.first, panes.map(\.name) == old.map(\.name),
              try await WorkspacePaneEntityQuery().entities(for: old.map(\.reference)).isEmpty else {
            throw AkittyError.core("Attachment did not replace the interrupted host's pane references.")
        }
        let window = try app.resolveWorkspaceIntent(first.id).0
        defer { window.window?.close() }
        try await waitForLayout(window, count: count, legacy: legacy)
        if !legacy {
            guard window.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3]],
                  window.active?.session.workspacePane?.id == 3 else {
                throw AkittyError.core("The recovered workspace lost its split, tabs or selected pane.")
            }
        }
        for (pane, prior) in zip(panes, old) {
            let view = try app.resolveWorkspaceIntent(pane.id).1
            let status = GetWorkspacePaneStatusIntent()
            status.pane = pane
            try await wait("output produced while the host was absent") {
                view.snapshot?.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "detached-pid=\(prior.pid)!" } == true
            }
            // Wait beyond the display link's one-second activity window.
            // Only updates from the helper or the legacy timer should
            // expose the delayed result. Do not send another key or poll.
            let pid = try await shellPID(view, marker: "current-pid=", command: "sleep 1.3; printf '\\ncurrent-pid=%d!\\n' \"$$\"")
            guard try await status.perform().value?.state == "Attached", !view.session.acceptsLocalAgentRequests,
                  pid == prior.pid, view.hasWorkspaceUpdateSource == !legacy,
                  window.active === window.panes.last?.terminal else {
                throw AkittyError.core("Recovery changed the shell, focus, updates or review setting.")
            }
        }
        let focus = FocusWorkspacePaneIntent()
        focus.pane = first
        _ = try await focus.perform()
        guard let active = window.active, active === (try app.resolveWorkspaceIntent(first.id).1),
              !app.agentRequests.enabled, try app.terminalEntities().isEmpty else {
            throw AkittyError.core("Focus did not select the recovered workspace pane.")
        }
        let session: TerminalSession
        if legacy {
            session = active.session
        } else {
            // Confirm that editing a recovered group persists on the old
            // daemon and the original shells still belong to their panes.
            window.selectTab(at: 1)
            window.perform(.split)
            try await waitForLayout(window, count: 4)
            guard let added = window.active, added.session.workspacePane?.id == 4,
                  window.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3, 4]] else {
                throw AkittyError.core("Could not split the recovered workspace.")
            }
            let addedPID = try await shellPID(added, marker: "added=", command: "printf '\\nadded=%d!\\n' \"$$\"")
            let expected = old.map(\.pid) + [addedPID]
            window.window?.close()
            let again = try await attach(app, count: 4)
            guard Set(expected).count == 4, let last = again.last,
                  try await WorkspacePaneEntityQuery().entities(for: panes.map(\.id)).isEmpty else {
                throw AkittyError.core("Original pane references survived the second attachment.")
            }
            let owner = try app.resolveWorkspaceIntent(last.id).0
            try await waitForLayout(owner, count: 4)
            guard owner.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3, 4]],
                  let focused = owner.active, focused.session.workspacePane?.id == 4 else {
                throw AkittyError.core("The new pane was missing after reattachment.")
            }
            for (entity, pid) in zip(again, expected) {
                let view = try app.resolveWorkspaceIntent(entity.id).1
                guard !view.session.acceptsLocalAgentRequests,
                      try await shellPID(view, marker: "after=", command: "printf '\\nafter=%d!\\n' \"$$\"") == pid else {
                    throw AkittyError.core("Editing the recovered layout changed a shell or its review setting.")
                }
            }
            session = focused.session
        }
        _ = try await Task.detached { try session.endWorkspace() }.value
        guard try await app.workspaceClient.list(host: nil).isEmpty else {
            throw AkittyError.core("Recovered workspace did not end.")
        }
    }

    private static func attach(_ app: AkittyApplication, count: Int, legacy: Bool = false) async throws -> [WorkspacePaneEntity] {
        var detached = false
        for _ in 0..<200 {
            let entries = try await app.workspaceClient.list(host: nil)
            if entries.count == 1, let entry = entries.first, entry.name == "intent-test",
               !entry.attached, !entry.exited, entry.pane_count == (legacy ? nil : count) {
                detached = true; break
            }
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
        guard picker.step == 2 else {
            throw AkittyError.core("Expected two workspace confirmations, got \(picker.step).")
        }
        guard let result, result.count == count else {
            throw AkittyError.core("Attachment did not return the expected pane count.")
        }
        return result
    }

    @MainActor private final class Picker {
        var step = 0
        var failure = ""
        private weak var responded: NSWindow?
        static func find(_ id: String, _ view: NSView) -> NSView? {
            if view.accessibilityIdentifier() == id { return view }
            for child in view.subviews {
                if let result = find(id, child) { return result }
            }
            return nil
        }
        func respond() {
            // stopModal can return before AppKit has finished closing the panel.
            guard let modal = NSApp.modalWindow, modal !== responded, let content = modal.contentView else { return }
            responded = modal
            switch (step, modal.identifier?.rawValue) {
            case (0, "workspace-host-dialog"):
                guard (Self.find("workspace-host", content) as? NSTextField)?.stringValue == "" else {
                    failure = "Expected an empty host field."; NSApp.abortModal(); return
                }
            case (1, "workspace-picker-dialog"):
                guard let picker = Self.find("workspace-picker", content) as? NSPopUpButton, picker.numberOfItems == 1,
                      picker.titleOfSelectedItem?.contains("intent-test") == true,
                      Self.find("workspace-local-approval", content) == nil else {
                    failure = "Unexpected workspace picker contents."; NSApp.abortModal(); return
                }
            default: failure = "Unexpected modal window."; NSApp.abortModal(); return
            }
            step += 1
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
    }
}
