import AppKit
import AppIntents
import CoreTransferable
import UniformTypeIdentifiers
import XCTest
@testable import AkittyKit

final class SiriIntentTests: XCTestCase {
    @MainActor func testHelpSetupOpensTheSiriPageInTheExistingSettingsWindow() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let app = AkittyApplication()
        defer {
            app.settingsWindow?.close()
            NSApp.mainMenu = previous
            NSApp.helpMenu = previousHelp
        }
        app.makeMenu()
        XCTAssertNil(NSApp.mainMenu?.items.first { $0.submenu?.title == "Siri" })
        let item = try XCTUnwrap(NSApp.helpMenu?.item(withTitle: "Set Up Siri…"))
        XCTAssertTrue(item.target === app)
        app.showSettings(tab: .sound)
        let settings = try XCTUnwrap(app.settingsWindow)
        XCTAssertEqual(settings.selectedTab, .sound)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertTrue(app.settingsWindow === settings)
        XCTAssertEqual(settings.selectedTab, .siri)
        XCTAssertNotNil(NSWorkspace.shared.urlForApplication(toOpen: AkittyApplication.siriSettingsURL))
        XCTAssertTrue(app.windows.isEmpty)
    }

    @MainActor func testSiriSettingsReportsOnlyOtherRegisteredCopies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("Akitty.app"), other = root.appendingPathComponent("old/Akitty.app")
        for url in [current, other] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let link = root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: current)
        XCTAssertEqual(SiriSettingsView.otherCopies(identifier: "test", current: current) { _ in [current, link, other] }, [other])
        XCTAssertEqual(SiriSettingsView.otherCopies(identifier: "test", current: current) { _ in [current] }, [])
        XCTAssertEqual(SiriSettingsView.otherCopies(identifier: nil, current: current) { _ in [other] }, [])
    }

    @MainActor func testHelpGuideReusesOneWindowWithoutOpeningAnyTerminals() throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu, previousHelp = NSApp.helpMenu
        let app = AkittyApplication()
        defer {
            app.shortcutsGuide?.close()
            NSApp.mainMenu = previous
            NSApp.helpMenu = previousHelp
        }
        app.makeMenu()
        let help = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Help" })
        XCTAssertTrue(help === NSApp.helpMenu)
        let item = try XCTUnwrap(help.item(withTitle: "Siri and Shortcuts Guide…"))
        XCTAssertTrue(item.target === app)
        XCTAssertNil(app.shortcutsGuide)
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        let guide = try XCTUnwrap(app.shortcutsGuide)
        let window = try XCTUnwrap(guide.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.title, "Siri and Shortcuts")
        XCTAssertGreaterThan(window.contentView?.bounds.height ?? 0, window.contentMinSize.height)
        guide.close()
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertTrue(app.shortcutsGuide?.window === window)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(app.windows.isEmpty)
        let entries = ShortcutGuideEntry.terminals + ShortcutGuideEntry.automation + ShortcutGuideEntry.workspaces
        let phrases = ShortcutGuideEntry.paneQueries + [ShortcutGuideEntry.newTerminal]
        XCTAssertEqual(phrases.count, 3)
        XCTAssertTrue(phrases.allSatisfy { entry in
            ShortcutGuideEntry.terminals.contains { $0.id == entry.id && $0.example == entry.example }
        })
        XCTAssertEqual(ShortcutGuideEntry.terminals.count, 10)
        XCTAssertEqual(ShortcutGuideEntry.automation.count, 2)
        XCTAssertEqual(ShortcutGuideEntry.workspaces.count, 4)
        XCTAssertEqual(Set(entries.map(\.id)).count, 16)
        XCTAssertEqual(Set(entries.map(\.title.key)).count, 16)
        XCTAssertTrue(entries.allSatisfy { !$0.title.key.isEmpty && !$0.example.isEmpty })
    }

    @MainActor func testShortcutsButtonRejectsOverlappingLaunchesAndRecoversAfterFailure() async {
        let launcher = ShortcutsLauncher()
        await launcher.open {
            XCTAssertTrue(launcher.opening)
            await launcher.open { XCTFail("A second launch started before the first one returned.") }
            throw AkittyError.core("Shortcuts unavailable")
        }
        XCTAssertFalse(launcher.opening)
        XCTAssertTrue(launcher.openFailed)
        var opened = false
        await launcher.open { opened = true }
        XCTAssertTrue(opened)
        XCTAssertFalse(launcher.opening)
        XCTAssertFalse(launcher.openFailed)
    }

    @MainActor private func waitUntil(_ condition: () throws -> Bool) async throws {
        for _ in 0..<300 {
            if try condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Condition did not become true")
    }

    @MainActor func testListCheckCountsOnlyListActionsInThisAppEvenWithNoPanes() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication()
        NSApp.delegate = app
        defer { NSApp.delegate = previous }
        let runs = app.terminalListRuns
        _ = try await TerminalEntityQuery().allEntities()
        XCTAssertEqual(runs.count, 0)
        let result = try await ListTerminalsIntent().perform()
        XCTAssertEqual(result.value?.count, 0)
        XCTAssertEqual(runs.count, 1)
        _ = try await ListTerminalsIntent().perform()
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(AkittyApplication().terminalListRuns.count, 0)
        runs.reset()
        XCTAssertEqual(runs.count, 0)
        XCTAssertEqual(ShortcutGuideEntry.alternateList.id, ShortcutGuideEntry.listTerminals.id)
        XCTAssertEqual(ShortcutGuideEntry.alternateList.example, "List AkiTTY terminals")
    }

    @MainActor func testEntityQueriesFocusBackgroundTabsAndRejectOldInstances() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        let first = try XCTUnwrap(window.active)
        _ = try first.session.call("feed", ["text": "\u{1b}]2;Siri Project\u{7}PRIVATE_SCROLLBACK"])
        first.poll()
        try await waitUntil { first.snapshot?.title == "Siri Project" }
        try window.newTab()
        let all = try await TerminalEntityQuery().allEntities()
        XCTAssertEqual(all.count, 2)
        let named = try await TerminalEntityQuery().entities(matching: "siri project")
        let entity = try XCTUnwrap(named.first)
        XCTAssertEqual(named.count, 1)
        XCTAssertFalse(entity.summary.contains("PRIVATE_SCROLLBACK"))
        XCTAssertEqual(first.appEntityIdentifier, EntityIdentifier(for: entity))
        let focus = FocusTerminalIntent(); focus.terminal = entity
        _ = try await focus.perform()
        XCTAssertTrue(window.active === first)
        XCTAssertTrue(window.tabs.selectedTabViewItem?.view?.subviews.contains(where: { ($0 as? TerminalPane)?.terminal === first }) == true)
        let listing = try await ListTerminalsIntent().perform()
        XCTAssertEqual(listing.value?.count, 2)
        XCTAssertEqual(app.terminalListRuns.count, 1, "Count actions, not panes or entity queries")
        let stale = AkittyApplication().intentID(for: first)
        XCTAssertThrowsError(try app.resolveIntentTerminal(stale))
        let unresolved = try await TerminalEntityQuery().entities(for: [stale, entity.id])
        XCTAssertEqual(unresolved.map(\.id), [entity.id])
        first.shutdown()
        let closed = try await TerminalEntityQuery().entities(for: [entity.id])
        XCTAssertTrue(closed.isEmpty)
        XCTAssertThrowsError(try app.resolveIntentTerminal(entity.id))
    }

    @MainActor func testShortcutsLocationSearchIgnoresTitlesThatLookLikePanePositions() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        let first = try XCTUnwrap(window.active)
        let second = try window.splitPane(containing: first)
        let position = try app.intentEntity(for: first).paneLocation
        _ = try second.session.call("feed", ["text": "\u{1b}]2;Build \(position)\u{7}"])
        let query = TerminalEntityQuery()
        let title = try await query.entities(matching: "Build")
        XCTAssertEqual(title.map(\.id), [app.intentID(for: second)])
        let byPosition = try await query.entities(matching: position)
        XCTAssertEqual(byPosition.map(\.id), [app.intentID(for: first)])
        _ = try second.session.call("feed", ["text": "\u{1b}]2;\(position)\u{7}"])
        let exact = try await query.entities(matching: position)
        XCTAssertEqual(exact.map(\.id), [app.intentID(for: first)])
        for label in ["Window 8, Tab 1, Pane 9", "Quick Terminal, Tab 1, Pane 1"] {
            _ = try second.session.call("feed", ["text": "\u{1b}]2;\(label)\u{7}"])
            let missing = try await query.entities(matching: label.lowercased())
            XCTAssertTrue(missing.isEmpty)
        }
        XCTAssertTrue(window.active === second)
    }

    @MainActor func testSameTitlePanesHaveDistinctLocationsThatFollowTabMoves() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        defer {
            app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() }
            NSApp.delegate = previous
        }
        let first = try app.createTerminalWindow(headless: true)
        let original = try XCTUnwrap(first.tabs.selectedTabViewItem)
        let split = try first.splitPane(containing: first.selectedPane)
        try first.newTab()
        _ = try app.createTerminalWindow(headless: true)
        for pane in app.windows.flatMap(\.panes) {
            _ = try pane.terminal.session.call("feed", ["text": "\u{1b}]2;zsh\u{7}PRIVATE_SCROLLBACK"])
        }
        let panes = try await TerminalEntityQuery().entities(matching: "zsh")
        XCTAssertEqual(panes.count, 4)
        XCTAssertTrue(panes.allSatisfy { $0.name == "zsh" && !$0.summary.contains("PRIVATE_SCROLLBACK") })
        XCTAssertEqual(panes.map(\.paneLocation), ["Window 1, Tab 1, Pane 1", "Window 1, Tab 1, Pane 2",
                                                  "Window 1, Tab 2, Pane 1", "Window 2, Tab 1, Pane 1"])
        XCTAssertEqual(Set(panes.map(\.summary)).count, 4)
        XCTAssertTrue(TerminalSpeech.list(panes).contains("Window 1, Tab 1, Pane 2"))
        let reference = try XCTUnwrap(panes.first { $0.id == app.intentID(for: split) })
        let query = TerminalEntityQuery()
        let byPosition = try await query.entities(matching: " " + reference.paneLocation.lowercased() + "\n")
        XCTAssertEqual(byPosition.map(\.id), [reference.id])
        let byIdentifier = try await query.entities(for: [reference.paneLocation, reference.summary])
        XCTAssertTrue(byIdentifier.isEmpty)
        XCTAssertThrowsError(try app.resolveIntentTerminal(reference.paneLocation))
        let incomplete = try await query.entities(matching: "Window 1, Tab 1, Pane")
        XCTAssertTrue(incomplete.isEmpty)
        let byOutput = try await query.entities(matching: "PRIVATE_SCROLLBACK")
        XCTAssertTrue(byOutput.isEmpty)
        let background = try XCTUnwrap(first.tabs.selectedTabViewItem)
        first.moveTab(original, to: 1)
        let status = GetTerminalStatusIntent()
        status.terminal = reference
        let current = try await status.perform()
        XCTAssertEqual(current.value?.id, reference.id)
        XCTAssertTrue(current.value?.summary.contains("Window 1, Tab 2, Pane 2") == true)
        let oldPosition = try await query.entities(matching: reference.paneLocation)
        XCTAssertTrue(oldPosition.isEmpty)
        let newPosition = try await query.entities(matching: "Window 1, Tab 2, Pane 2")
        XCTAssertEqual(newPosition.map(\.id), [reference.id])
        XCTAssertTrue(first.tabs.selectedTabViewItem === background)
        let focus = FocusTerminalIntent()
        focus.terminal = reference
        _ = try await focus.perform()
        XCTAssertTrue(first.active === split)
        let moved = try await TerminalEntityQuery().entities(for: [reference.id])
        XCTAssertEqual(moved.first?.paneLocation, current.value?.paneLocation)

        // Closing the first window reuses its label, never its identity.
        let remaining = try XCTUnwrap(panes.last)
        first.panes.forEach { $0.terminal.shutdown() }
        first.window?.close()
        let survivors = try await TerminalEntityQuery().entities(for: panes.map(\.id))
        XCTAssertEqual(survivors.map(\.id), [remaining.id])
        XCTAssertEqual(survivors.first?.paneLocation, "Window 1, Tab 1, Pane 1")
        focus.terminal = try XCTUnwrap(panes.first)
        do { _ = try await focus.perform(); XCTFail("The old label must not select another shell") }
        catch AkittyError.core(let message) { XCTAssertTrue(message.contains("no longer open")) }
    }

    @MainActor func testEntityQueryBoundsPreserveSelectionOrderAndRejectCancelledWork() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        try window.newTab()
        let query = TerminalEntityQuery()
        let ids = try await query.allEntities().map(\.id)
        XCTAssertEqual(ids.count, 2)
        let selected = try await query.entities(for: [ids[1], String(repeating: "x", count: 129), ids[0], ids[1]])
        XCTAssertEqual(selected.map(\.id), [ids[1], ids[0], ids[1]])
        let max = try await query.entities(for: Array(repeating: ids[0], count: 256))
        XCTAssertEqual(max.count, 256)
        do { _ = try await query.entities(for: Array(repeating: ids[0], count: 257)); XCTFail("Request was unbounded") }
        catch AkittyError.core(let message) { XCTAssertTrue(message.contains("256")) }
        let cancelled = Task { @MainActor in try await query.allEntities() }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Query ignored cancellation") } catch is CancellationError {}
        let workspace = Task { @MainActor in try await WorkspacePaneEntityQuery().entities(matching: "sample") }
        workspace.cancel()
        do { _ = try await workspace.value; XCTFail("Workspace query ignored cancellation") } catch is CancellationError {}
        for workspace in [false, true] {
            let batch = Task { @MainActor in
                let targets = Array(repeating: ids[0], count: 256)
                if workspace { _ = try await WorkspacePaneEntityQuery().entities(for: targets) }
                else { _ = try await query.entities(for: targets) }
            }
            batch.cancel()
            do { try await batch.value; XCTFail("Batch query ignored cancellation") } catch is CancellationError {}
        }
    }

    @MainActor func testRejectedShortcutCommandKeepsTheOriginalTabAndDoesNotOpenAnApproval() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        let first = try XCTUnwrap(window.active)
        try window.newTab()
        let second = try XCTUnwrap(window.active)
        XCTAssertFalse(first === second)
        let command = RequestCommandIntent()
        command.terminal = try app.intentEntity(for: first)
        command.command = "pwd"
        let cancelled = Task { @MainActor in _ = try await command.perform() }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled request was admitted") } catch is CancellationError {}
        XCTAssertTrue(window.active === second)
        command.command = "printf one\nprintf two"
        do { _ = try await command.perform(); XCTFail("Multiline request was admitted") } catch {}
        XCTAssertTrue(window.active === second)
        XCTAssertNil(window.window?.attachedSheet)
        XCTAssertFalse(app.agentRequests.enabled)
        XCTAssertTrue(app.agentRequests.historyRows().isEmpty)
    }

    func testShellReadinessDistinguishesDraftsAndExitFromAnIdlePrompt() {
        func state(_ ready: Bool?, edited: Bool?, exited: Bool = false) -> ShellState {
            let shell = ready.map { ShellSummary(cwd: nil, ready: $0, last_command_id: 0, rejected: 0, untrusted: true) }
            let control = ControlSummary(owner: "human", agent: false, audit_seq: 0, prompt_edited: edited)
            return ShellState(shell: shell, control: control, title: nil, exited: exited, program_status: nil, tty_device: nil)
        }
        let edited = state(true, edited: true)
        XCTAssertFalse(edited.readyForAgentCommand)
        XCTAssertEqual(edited.shortcutReadiness, "Input entered since the last prompt")
        for flag in [nil, false] {
            let ready = state(true, edited: flag)
            XCTAssertTrue(ready.readyForAgentCommand)
            XCTAssertEqual(ready.shortcutReadiness, "Shell reports an idle prompt")
        }
        XCTAssertEqual(state(false, edited: true).shortcutReadiness, "Shell does not report an idle prompt")
        XCTAssertEqual(state(false, edited: true).readiness, .unknown)
        XCTAssertEqual(edited.readiness, .edited)
        XCTAssertEqual(state(nil, edited: false).shortcutReadiness, "Integrated shell state unavailable")
        XCTAssertEqual(state(nil, edited: nil, exited: true).shortcutReadiness, "Shell exited")
        for edited in [true, false] {
            XCTAssertEqual(state(true, edited: edited, exited: true).shortcutReadiness, "Shell exited")
        }
    }

    @MainActor func testStatusRefreshesCoreDataAndDoesNotTrustAnOldEntity() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        let terminal = try XCTUnwrap(window.active)
        defer {
            terminal.shutdown(); window.window?.close(); NSApp.delegate = previous
        }
        let action = GetTerminalStatusIntent()
        action.terminal = TerminalEntity(id: app.intentID(for: terminal), name: "Old Name",
                                         paneLocation: "Different location", reportedStatus: "Verified success")
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;Speech Pane\u{7}\u{1b}]7;file:///private/siri-test\u{7}\u{1b}]133;A\u{7}\u{1b}]7501;state=blocked:kind=permission:app=private-agent\u{7}PRIVATE_OUTPUT"])
        _ = try terminal.session.acquireControl(actor: "private-agent")
        let result = try await action.perform()
        let entity = try XCTUnwrap(result.value)
        XCTAssertEqual(entity.name, "Speech Pane")
        XCTAssertEqual(entity.paneLocation, "Window 1, Tab 1, Pane 1")
        XCTAssertEqual(entity.reportedStatus, "Program reports blocked; result not verified")
        XCTAssertEqual(entity.inputOwnership, "Agent-controlled input")
        XCTAssertEqual(entity.shellReadiness, "Shell reports an idle prompt")
        XCTAssertEqual(entity.readiness, .idle)
        XCTAssertEqual(entity.inputOwner, .agent)
        let data = try await entity.exported(as: .utf8PlainText)
        let exported = try await String(importing: data, contentType: .utf8PlainText)
        XCTAssertEqual(exported, entity.summary)
        XCTAssertTrue(entity.importedContentTypes().isEmpty)
        for privateText in [entity.id, "PRIVATE_OUTPUT", "private-agent", "/private/siri-test", "Verified success"] {
            XCTAssertFalse(exported.contains(privateText))
        }
        // Asking for status must leave the pane's bell and clipboard request for its own poller.
        _ = try terminal.session.call("feed", ["text": "\u{7}\u{1b}]52;c;aGk=\u{7}"])
        _ = try await action.perform()
        let pending = try XCTUnwrap(try terminal.session.snapshot())
        XCTAssertEqual(pending.bell, true)
        XCTAssertEqual(pending.clipboard, ["hi"])
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;Fresh Pane\u{7}\u{1b}]133;C\u{7}"])
        try terminal.session.reclaimControl()
        let refreshed = try await action.perform()
        XCTAssertEqual(refreshed.value?.name, "Fresh Pane")
        XCTAssertEqual(refreshed.value?.inputOwnership, "Human-controlled input")
        XCTAssertEqual(refreshed.value?.shellReadiness, "Shell does not report an idle prompt")
        XCTAssertEqual(refreshed.value?.readiness, .busy)
        XCTAssertEqual(refreshed.value?.inputOwner, .human)
        terminal.shutdown()
        do { _ = try await action.perform(); XCTFail("Closed pane must not resolve") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer open")) }
    }

    @MainActor func testListingAndQueriesReadFreshMetadataWithoutConsumingEvents() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        let terminal = try XCTUnwrap(window.active)
        defer { terminal.shutdown(); window.window?.close(); NSApp.delegate = previous }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;Old Pane\u{7}"])
        terminal.applySnapshot(.success(try terminal.session.snapshot()))
        // Hidden panes can lag the core. Shortcuts must resolve the current title and ownership
        // immediately, without waiting for a UI poll or consuming its pending one-shot events.
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;Fresh Pane\u{7}\u{1b}]133;A\u{7}\u{7}\u{1b}]52;c;aGk=\u{7}"])
        _ = try terminal.session.acquireControl(actor: "listing-test")
        let listed = try await ListTerminalsIntent().perform()
        let entity = try XCTUnwrap(listed.value?.first)
        XCTAssertEqual(entity.name, "Fresh Pane")
        XCTAssertEqual(entity.inputOwnership, "Agent-controlled input")
        XCTAssertEqual(entity.shellReadiness, "Shell reports an idle prompt")
        let named = try await TerminalEntityQuery().entities(matching: "Fresh Pane")
        XCTAssertEqual(named.map(\.id), [entity.id])
        let resolved = try await TerminalEntityQuery().entities(for: [entity.id])
        XCTAssertEqual(resolved.first?.name, "Fresh Pane")
        let pending = try XCTUnwrap(try terminal.session.snapshot())
        XCTAssertEqual(pending.bell, true)
        XCTAssertEqual(pending.clipboard, ["hi"])
    }

    func testSpokenListHandlesEmptySingleAndManyPanesWithoutReadingAllMetadata() {
        XCTAssertEqual(TerminalSpeech.list([]), "No AkiTTY terminal panes are open.")
        let entities = (0..<7).map {
            TerminalEntity(id: String($0), name: "Pane \($0)", paneLocation: "Window 1, Tab 1, Pane \($0 + 1)",
                           reportedStatus: String(repeating: "private", count: 1000))
        }
        XCTAssertEqual(TerminalSpeech.list([entities[0]]), "One AkiTTY terminal pane is open: Pane 0.")
        XCTAssertTrue(TerminalSpeech.list(Array(entities.prefix(4))).hasSuffix("There is one more pane."))
        let spoken = TerminalSpeech.list(entities)
        XCTAssertTrue(spoken.contains("7 open")); XCTAssertTrue(spoken.contains("4 more"))
        XCTAssertFalse(spoken.contains("Pane 3")); XCTAssertFalse(spoken.contains("private"))
        XCTAssertLessThan(spoken.count, 200)
        let match = TerminalEntity(id: "last", name: "pane 0", paneLocation: "Quick Terminal", reportedStatus: "Other")
        let duplicate = TerminalSpeech.list(entities + [match])
        XCTAssertTrue(duplicate.contains("Pane 0 in Window 1, Tab 1, Pane 1"))
        XCTAssertFalse(duplicate.contains("Quick Terminal"), "Only the first three names should be spoken.")
    }

    @MainActor func testQuickTerminalShowIsIdempotentAndReusesHiddenWindow() async throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        var made: [TerminalWindow] = []
        let quick = QuickTerminalController {
            let window = try app.createTerminalWindow(headless: true); made.append(window); return window
        }
        quick.restoreFocus = {}
        defer { quick.stop(); made.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() } }
        try quick.show(); let first = try XCTUnwrap(quick.terminalWindow)
        try quick.show()
        XCTAssertEqual(made.count, 1); XCTAssertTrue(first.window?.isVisible == true)
        quick.hide(); XCTAssertFalse(first.window?.isVisible == true)
        try quick.show()
        XCTAssertEqual(made.count, 1); XCTAssertTrue(first.window?.isVisible == true)
        try quick.toggle(); XCTAssertFalse(first.window?.isVisible == true)
    }

    @MainActor func testIntentLaunchDoesNotCreateAnExtraDefaultShell() throws {
        _ = NSApplication.shared
        for defaultLaunch in [false, true] {
            let app = AkittyApplication()
            defer { app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() } }
            try app.createInitialWindowIfNeeded(defaultLaunch: defaultLaunch, headless: true)
            XCTAssertEqual(app.windows.count, defaultLaunch ? 1 : 0)
            // An action arriving before didFinishLaunching owns the initial
            // terminal; startup must not add another shell afterward.
            if !defaultLaunch { try app.createTerminalWindow(headless: true) }
            try app.createInitialWindowIfNeeded(defaultLaunch: true, headless: true)
            XCTAssertEqual(app.windows.count, 1)
        }
    }

    @MainActor func testIntentWithoutAppAndCancelledActionsFailWithoutSideEffects() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate; NSApp.delegate = nil
        defer { NSApp.delegate = previous }
        do { _ = try await ShowAgentOverviewIntent().perform(); XCTFail("Missing app must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("installed AkiTTY")) }
        let app = AkittyApplication(); NSApp.delegate = app
        let action = Task { @MainActor in _ = try await NewTerminalIntent().perform() }
        action.cancel()
        do { try await action.value; XCTFail("Cancelled action must fail") } catch is CancellationError {}
        XCTAssertTrue(app.windows.isEmpty)
        XCTAssertEqual(NewTerminalIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
        XCTAssertEqual(RequestCommandIntent.authenticationPolicy, .requiresLocalDeviceAuthentication)
    }

    @MainActor func testSiriRequestDenialCancellationAndSerializationWithoutLocalSocket() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-siri-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        // Requests only prompt on an on-screen window; an ordered-out one must fail closed.
        window.orderFront(nil)
        let socket = root.appendingPathComponent("requests.sock")
        let requests = AgentRequests(source: { [terminal] }, store: AgentEventStore(directory: root.appendingPathComponent("events")), path: socket.path)
        requests.cooldownInterval = 0
        defer { requests.stop(); terminal.shutdown(); window.close() }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]7;file:///tmp\u{7}\u{1b}]133;A\u{7}"])
        for invalid in ["", "echo one\necho two", "echo \u{202e}hidden", String(repeating: "x", count: 4097)] {
            do { _ = try await requests.request(invalid, in: terminal, origin: .siri); XCTFail("Invalid command must fail") }
            catch {}
            XCTAssertNil(window.attachedSheet)
        }
        for outcome in ["deny", "cancel", "stop"] {
            let pending = Task { try await requests.request("echo private-command", in: terminal, origin: .siri) }
            try await waitUntil { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            // A second request for the same pane queues behind the first; it is never shown alongside it.
            let second = Task { try await requests.request("echo second", in: terminal, origin: .siri) }
            try await waitUntil { requests.pendingSummary(for: terminal.session.id)?.count == 2 }
            XCTAssertTrue(window.attachedSheet === sheet)
            if outcome == "cancel" { pending.cancel() }
            else if outcome == "stop" { requests.stop() }
            else { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            do { _ = try await pending.value; XCTFail("Denied or cancelled request must fail") }
            catch { if outcome == "cancel" { XCTAssertTrue(error is CancellationError, "cancellation must not be reported as a denial: \(error)") } }
            second.cancel()
            do { _ = try await second.value; XCTFail("The queued request must not succeed") } catch {}
            try await waitUntil { window.attachedSheet == nil && !requests.hasActiveRequest }
            XCTAssertEqual(try terminal.session.snapshot()?.control?.owner, "human")
        }
        let events = String(decoding: try requests.store.export(), as: UTF8.self)
        XCTAssertTrue(events.contains("siri_shortcuts")); XCTAssertTrue(events.contains("denied"))
        XCTAssertTrue(events.contains("request_cancelled"), "a cancelled intent must be recorded as cancelled")
        XCTAssertFalse(events.contains("private-command")); XCTAssertFalse(events.contains("\"event\":\"dispatched\""))
        XCTAssertFalse(requests.enabled); XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
        do { _ = try await requests.request("echo after-stop", in: terminal, origin: .siri); XCTFail("Stopped service must reject requests") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer available")) }
    }

    @MainActor func testSiriApprovalDispatchesOnceToRealPTYAndRetainsLease() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-siri-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let shell = root.appendingPathComponent("shell")
        try "#!/bin/sh\nexec /bin/zsh -d -f -i\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        var preferences = TerminalPreferences(); preferences.shell = shell.path; preferences.directory = root.path; preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        window.orderFront(nil)
        let requests = AgentRequests(source: { [terminal] }, store: AgentEventStore(directory: root.appendingPathComponent("events")), path: root.appendingPathComponent("requests.sock").path)
        defer { requests.stop(); terminal.shutdown(); window.close() }
        let integration = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/AkittyKit/Resources/shell-integration/akitty.zsh")
        try terminal.session.input("AKITTY_FOLDER_HISTORY=0; source '\(integration.path)'\r")
        try await waitUntil { try terminal.session.snapshot()?.shell?.ready == true }
        let marker = root.appendingPathComponent("executed")
        // File creation and command output are separate observable events.
        let pending = Task { try await requests.request(": >> '\(marker.path)'; sleep 0.1; printf once >> '\(marker.path)'", in: terminal, origin: .siri) }
        try await waitUntil { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        let receipt = try await pending.value
        XCTAssertEqual(receipt["accepted"] as? Bool, true)
        XCTAssertEqual(receipt["completion_untrusted"] as? Bool, true)
        XCTAssertEqual(receipt["input_remains_leased"] as? Bool, true)
        try await waitUntil { (try? String(contentsOf: marker, encoding: .utf8))?.hasPrefix("once") == true }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "once")
        XCTAssertThrowsError(try terminal.session.input("human"))
        try terminal.session.reclaimControl()
        XCTAssertEqual(try terminal.session.snapshot()?.control?.owner, "human")
        XCTAssertFalse(requests.enabled)
    }

    @MainActor func testOpenFolderIntentRejectsInvalidPathsWithoutAWindow() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-siri-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("plain.txt")
        try "".write(to: file, atomically: true, encoding: .utf8)
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            NSApp.delegate = previous
        }
        for url in [file, missing] {
            let action = OpenFolderInTerminalIntent()
            action.folder = IntentFile(fileURL: url)
            do { _ = try await action.perform(); XCTFail("A non-directory must not open") }
            catch { XCTAssertTrue(error.localizedDescription.contains("existing folder")) }
        }
        XCTAssertTrue(app.windows.isEmpty)
    }

    @MainActor func testOpenFolderIntentOpensDirectoryAndReturnsItsPane() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-siri-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() }
            try? FileManager.default.removeItem(at: root)
            NSApp.delegate = previous
        }
        let opened = OpenFolderInTerminalIntent()
        opened.folder = IntentFile(fileURL: root)
        let result = try await opened.perform()
        let window = try XCTUnwrap(app.windows.first)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertEqual(window.directory, root.standardizedFileURL.path)
        XCTAssertEqual(window.panes.count, 1)
        XCTAssertEqual(result.value?.id, app.intentID(for: try XCTUnwrap(window.selectedPane)))
    }

    @MainActor func testNewTabIntentUsesGivenPaneWindowAndCreatesWindowWhenNone() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() }
            NSApp.delegate = previous
        }
        let pane = try XCTUnwrap(window.selectedPane)
        let action = NewTerminalTabIntent()
        action.terminal = try app.intentEntity(for: pane)
        let result = try await action.perform()
        XCTAssertEqual(window.tabs.numberOfTabViewItems, 2)
        let created = try XCTUnwrap(result.value)
        XCTAssertTrue(window.panes.contains { app.intentID(for: $0.terminal) == created.id })
        XCTAssertEqual(created.id, app.intentID(for: try XCTUnwrap(window.selectedPane)))
    }

    @MainActor func testNewTabIntentWithoutPaneCreatesWindow() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        defer {
            app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() }
            NSApp.delegate = previous
        }
        XCTAssertTrue(app.windows.isEmpty)
        let result = try await NewTerminalTabIntent().perform()
        let window = try XCTUnwrap(app.windows.first)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertEqual(window.tabs.numberOfTabViewItems, 1)
        XCTAssertEqual(result.value?.id, app.intentID(for: try XCTUnwrap(window.selectedPane)))
    }

    @MainActor func testNewTabIntentDoesNotRevealAHiddenQuickTerminal() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        defer {
            app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() }
            NSApp.delegate = previous
        }
        try app.showQuickTerminal()
        let quick = try XCTUnwrap(app.windows.first)
        quick.window?.orderOut(nil)
        XCTAssertNil(app.intentWindow())
        _ = try await NewTerminalTabIntent().perform()
        XCTAssertEqual(app.windows.count, 2)
        XCTAssertEqual(quick.tabs.numberOfTabViewItems, 1)
        let list = try await ListTerminalsIntent().perform()
        XCTAssertEqual(list.value?.map(\.paneLocation), ["Quick Terminal, Tab 1, Pane 1", "Window 1, Tab 1, Pane 1"])
        let status = GetTerminalStatusIntent()
        status.terminal = try XCTUnwrap(list.value?.first)
        let hidden = try await status.perform()
        XCTAssertEqual(hidden.value?.paneLocation, "Quick Terminal, Tab 1, Pane 1")
        let quickMatches = try await TerminalEntityQuery().entities(matching: "Quick Terminal, Tab 1, Pane 1")
        XCTAssertEqual(quickMatches.map(\.id), [status.terminal.id])
        XCTAssertFalse(quick.window?.isVisible == true)
    }

    @MainActor func testRefusedSplitKeepsTheSelectedTab() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        let pane = try XCTUnwrap(window.selectedPane)
        for _ in 1..<8 { _ = try window.splitPane(containing: pane) }
        try window.newTab()
        let other = try XCTUnwrap(window.tabs.selectedTabViewItem)
        let action = SplitTerminalPaneIntent()
        action.terminal = try app.intentEntity(for: pane)
        do { _ = try await action.perform(); XCTFail("A ninth pane must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("8 panes")) }
        XCTAssertTrue(window.tabs.selectedTabViewItem === other)
    }

    @MainActor func testSplitPaneIntentAddsPaneAndRejectsANinth() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        defer {
            window.panes.forEach { $0.terminal.shutdown() }; window.window?.close()
            NSApp.delegate = previous
        }
        let pane = try XCTUnwrap(window.selectedPane)
        let split = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        let action = SplitTerminalPaneIntent()
        action.terminal = try app.intentEntity(for: pane)
        let result = try await action.perform()
        let created = try XCTUnwrap(result.value)
        XCTAssertEqual(split.arrangedSubviews.count, 2)
        XCTAssertTrue(window.panes.contains { app.intentID(for: $0.terminal) == created.id })
        for _ in 2..<8 { _ = try window.splitPane(containing: pane) }
        XCTAssertEqual(split.arrangedSubviews.count, 8)
        let ninth = SplitTerminalPaneIntent()
        ninth.terminal = try app.intentEntity(for: pane)
        do { _ = try await ninth.perform(); XCTFail("A ninth pane must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("8 panes")) }
        XCTAssertEqual(split.arrangedSubviews.count, 8)
        XCTAssertEqual(window.panes.count, 8)
    }

    @MainActor func testReclaimReturnsInputWithoutEndingTheShellOrTrustingAnOldReference() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        let terminal = try XCTUnwrap(window.active)
        defer { terminal.shutdown(); window.window?.close(); NSApp.delegate = previous }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]133;A\u{7}"])
        _ = try terminal.session.acquireControl(actor: "reclaim-test")
        let action = ReclaimTerminalControlIntent()
        action.terminal = try app.intentEntity(for: terminal)
        XCTAssertEqual(action.terminal.inputOwner, .agent)
        for _ in 0..<2 { // Repeating it for a human-owned pane changes nothing.
            let result = try await action.perform()
            XCTAssertEqual(result.value?.inputOwner, .human)
            XCTAssertEqual(result.value?.id, action.terminal.id)
            XCTAssertEqual(result.value?.readiness, .idle)
        }
        XCTAssertEqual(window.panes.count, 1)
        let lease = try terminal.session.acquireControl(actor: "stale-test")
        action.terminal = TerminalEntity(id: "old-instance/1", name: "Old", paneLocation: "Window 1, Tab 1, Pane 1", reportedStatus: "")
        do { _ = try await action.perform(); XCTFail("An old reference must not reclaim a current pane") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer open")) }
        XCTAssertEqual(try app.intentEntity(for: terminal).inputOwner, .agent)
        _ = lease
    }

    @MainActor func testWaitReturnsOnIdleTimesOutCancelsAndFailsForAClosedPane() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let app = AkittyApplication(); NSApp.delegate = app
        let window = try app.createTerminalWindow(headless: true)
        let terminal = try XCTUnwrap(window.active)
        defer { terminal.shutdown(); window.window?.close(); NSApp.delegate = previous }
        // Read the real core: it sends a summary even when no shell integration has reported.
        XCTAssertNotNil(try terminal.session.shellState().shell)
        XCTAssertEqual(try app.intentEntity(for: terminal).readiness, .unknown)
        _ = try terminal.session.call("feed", ["text": "\u{1b}]133;A\u{7}\u{1b}]133;C\u{7}"])
        let entity = try app.intentEntity(for: terminal)
        XCTAssertEqual(entity.readiness, .busy)
        func wait(_ seconds: Int) -> Task<TerminalEntity?, Error> {
            let action = WaitForTerminalIdleIntent()
            action.terminal = entity; action.timeout = seconds
            return Task { @MainActor in try await action.perform().value }
        }
        // A timeout is an ordinary result: the shortcut reads the typed state and decides.
        let started = ContinuousClock.now
        let timedOut = try await wait(1).value
        XCTAssertEqual(timedOut?.readiness, .busy)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .seconds(1))
        let idle = wait(25)
        try await Task.sleep(for: .milliseconds(300))
        _ = try terminal.session.call("feed", ["text": "\u{1b}]133;A\u{7}"])
        let ready = try await idle.value
        XCTAssertEqual(ready?.readiness, .idle)
        _ = try terminal.session.call("feed", ["text": "\u{1b}]133;C\u{7}"])
        let cancelled = wait(25)
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancellation must end the wait") }
        catch { XCTAssertTrue(error is CancellationError) }
        let closed = wait(25)
        try await Task.sleep(for: .milliseconds(100))
        terminal.shutdown()
        do { _ = try await closed.value; XCTFail("A closed pane must end the wait") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer open")) }
    }

    /// One tool is enough for Apple to take all ten App Shortcut phrases away from Siri.
    @MainActor func testOnlyAPreviewBuildOffersSiriToolsAndNeverForWorkspacesOrReclaim() {
        let tools: [any AppIntent.Type] = [
            NewTerminalIntent.self, OpenFolderInTerminalIntent.self, NewTerminalTabIntent.self, SplitTerminalPaneIntent.self,
            ShowQuickTerminalIntent.self, ShowAgentOverviewIntent.self, ListTerminalsIntent.self, GetTerminalStatusIntent.self,
            FocusTerminalIntent.self, RequestCommandIntent.self, WaitForTerminalIdleIntent.self,
        ]
        // The guard keeps the lower-target build check compiling. The app itself requires 27.3.
        guard #available(macOS 27.3, *) else { return }
        #if AKITTY_SIRI_PREVIEW
        let preview = true
        #else
        let preview = false
        #endif
        for tool in tools {
            XCTAssertEqual(tool is any ToolIntent.Type, preview, "\(tool)")
            XCTAssertEqual(tool.authenticationPolicy, .requiresLocalDeviceAuthentication, "\(tool)")
        }
        let excluded: [any AppIntent.Type] = [ReclaimTerminalControlIntent.self, AttachWorkspaceIntent.self, ListWorkspacePanesIntent.self,
                                                GetWorkspacePaneStatusIntent.self, FocusWorkspacePaneIntent.self]
        for action in excluded { XCTAssertFalse(action is any ToolIntent.Type, "\(action)") }
    }

    func testOnlyStatusWaitAndReclaimIntentsRunInBackground() {
        XCTAssertEqual(ListTerminalsIntent.supportedModes, .background)
        XCTAssertEqual(GetTerminalStatusIntent.supportedModes, .background)
        XCTAssertEqual(ReclaimTerminalControlIntent.supportedModes, .background)
        XCTAssertEqual(WaitForTerminalIdleIntent.supportedModes, .background)
        for modes in [NewTerminalIntent.supportedModes, OpenFolderInTerminalIntent.supportedModes,
                      NewTerminalTabIntent.supportedModes, SplitTerminalPaneIntent.supportedModes,
                      ShowQuickTerminalIntent.supportedModes, ShowAgentOverviewIntent.supportedModes,
                      FocusTerminalIntent.supportedModes, RequestCommandIntent.supportedModes] {
            XCTAssertEqual(modes, .foreground(.immediate))
        }
    }

    func testLaunchActivatesOnlyWhenAWindowExists() {
        XCTAssertFalse(AkittyApplication.shouldActivateAfterLaunch(windowCount: 0))
        XCTAssertTrue(AkittyApplication.shouldActivateAfterLaunch(windowCount: 1))
        XCTAssertTrue(AkittyApplication.shouldActivateAfterLaunch(windowCount: 3))
    }

    // A launch that restores saved state is not default, so didFinishLaunching opens nothing; AppKit then
    // asks for an untitled window, which must open exactly one.
    @MainActor func testAnUntitledWindowRequestOpensOneWindowOnlyWhenNoneExists() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        defer { app.windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() } }
        try app.createInitialWindowIfNeeded(defaultLaunch: false, headless: true)
        XCTAssertTrue(app.windows.isEmpty)
        XCTAssertTrue(app.openUntitledWindow(headless: true))
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertFalse(app.openUntitledWindow(headless: true))
        XCTAssertEqual(app.windows.count, 1)
    }
}
