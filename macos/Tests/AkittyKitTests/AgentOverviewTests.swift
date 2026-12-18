import XCTest
import AppKit
@testable import AkittyKit

/// The overview shows host control apart from what programs and shells report, and never reads terminal text.
final class AgentOverviewTests: XCTestCase {
    func testDisconnectedWorkspaceCannotLookLikeAnActiveTurnOrApproval() {
        var attention = AgentAttention()
        attention.report("waiting", visible: false)
        let target = WorkspaceTarget(host: "lab", name: "tests")
        let row = AgentOverviewRow(sessionID: 1, snapshot: nil, requestsEnabled: true,
                                   pending: (count: 1, oldestWait: 4), agentSession: "Claude Code",
                                   attention: attention, workspace: target, workspacePane: 2, disconnected: true)
        XCTAssertEqual(row.state, "Disconnected")
        XCTAssertEqual(row.executionEntry, "Observation only")
        XCTAssertNil(row.attention)
        XCTAssertFalse(row.unread)
        XCTAssertEqual(row.agentSession, "—")
        XCTAssertEqual(row.approvals, "None")
        XCTAssertNil(row.approvalWait)
        XCTAssertEqual(AgentOverviewRow(sessionID: 1, snapshot: nil, workspace: target, stale: true).state, "Stale screen")
    }
    func testApprovalsColumnShowsHostQueueOnly() {
        XCTAssertEqual(AgentOverviewRow(sessionID: 1, snapshot: nil).approvals, "None")
        XCTAssertEqual(AgentOverviewRow(sessionID: 1, snapshot: nil, pending: (count: 2, oldestWait: 14.7)).approvals, "2 waiting · oldest 14 s")
    }

    func testHistoryShowsOnlyHostStateAndCountsQueueTimeAgainstTheDeadline() {
        var record = AgentRequests.RequestRecord(id: "a", pane: "instance/7", paneSession: 7,
            enqueued: 1, deadline: 121, workspaceName: nil, state: "queued")
        record.errorMessage = "untrusted private content"
        func row(at now: Double) -> AgentRequestHistoryRow {
            AgentRequestHistoryRow(record, now: now, canShow: true, canCheck: false)
        }
        XCTAssertEqual(row(at: 14.2).remaining, 107)
        XCTAssertFalse(row(at: 15).canShow)
        record.state = "awaiting_approval"
        XCTAssertEqual(row(at: 120.9).remaining, 1)
        XCTAssertTrue(row(at: 120.9).canShow)
        XCTAssertFalse(row(at: 121).canShow)
        XCTAssertEqual(row(at: 121).phase, .expired)
        record.approval = "human"; record.approvalDecision = "allowed"
        XCTAssertEqual(row(at: 121).phase, .finishing)
        XCTAssertFalse(row(at: 120).canShow)
        record.state = "outcome_unknown"
        XCTAssertTrue(row(at: 122).needsCheck)
        XCTAssertFalse(row(at: 122).canCheck)
        XCTAssertFalse(String(describing: row(at: 122)).contains("private content"))
        record.state = "allowed"; record.decision = true; record.approval = "saved_rule"
        XCTAssertEqual(row(at: 122).decision, "Saved rule · Allow")
        XCTAssertEqual(row(at: 122).kind, "Permission")
        XCTAssertEqual(row(at: 122).phase, .allowed)
    }

    @MainActor func testReturnBelongsToTableAndWindowCloseStopsRefreshTimer() throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() }; controller.window?.close() }
        var shown = 0, history = 0
        let overview = AgentOverviewController(source: { [controller] }, history: { history += 1 }) { _, _ in shown += 1 }
        defer { overview.close() }
        overview.showWindow(nil)
        overview.select(sessionID: controller.panes[0].terminal.session.id)
        XCTAssertEqual(overview.showButton.keyEquivalent, "", "Return must not override another focused action")
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: overview.window!.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        overview.table.keyDown(with: event)
        XCTAssertEqual(shown, 1)
        overview.historyButton.performClick(nil)
        XCTAssertEqual(history, 1)
        XCTAssertEqual(shown, 1)
        XCTAssertTrue(overview.refreshTimerActive)
        overview.window?.performClose(nil)
        XCTAssertFalse(overview.refreshTimerActive)
        overview.showWindow(nil)
        XCTAssertTrue(overview.refreshTimerActive)
    }

    @MainActor func testRefreshPreservesAccessibleCellsAndRemovedSelectionDoesNotRetargetActions() async throws {
        _ = NSApplication.shared
        let first = try TerminalWindow(app: AkittyApplication(), headless: true)
        let second = try TerminalWindow(app: AkittyApplication(), headless: true)
        var windows = [first, second]
        defer { [first, second].forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() } }
        let terminal = try XCTUnwrap(first.panes.first?.terminal)
        try await waitUntil(first) { terminal.snapshot != nil }
        let overview = AgentOverviewController(source: { windows }) { _, _ in }
        defer { overview.close() }
        overview.showWindow(nil)
        overview.select(sessionID: terminal.session.id)
        XCTAssertTrue(overview.window?.firstResponder === overview.table)
        let control = overview.table.column(withIdentifier: NSUserInterfaceItemIdentifier("control"))
        let cell = try XCTUnwrap(overview.table.view(atColumn: control, row: 0, makeIfNecessary: true) as? NSTextField)
        _ = try terminal.session.acquireControl(actor: "review-agent")
        try await waitUntil(first) { terminal.snapshot?.control?.agent == true }
        overview.refresh()
        XCTAssertTrue(cell === overview.table.view(atColumn: control, row: 0, makeIfNecessary: true))
        XCTAssertEqual(cell.accessibilityLabel(), "Control (host): Agent: review-agent")
        XCTAssertTrue(overview.reclaimButton.isEnabled)
        XCTAssertEqual(overview.table.selectedRow, 0)
        windows = [second]
        overview.refresh()
        XCTAssertEqual(overview.table.selectedRow, -1)
        XCTAssertFalse(overview.showButton.isEnabled)
        XCTAssertFalse(overview.reclaimButton.isEnabled)
    }

    @MainActor func testOverviewIncludesSplitPanesOtherWindowsAndHiddenQuickTerminal() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let first = try TerminalWindow(app: app, headless: true)
        let second = try TerminalWindow(app: app, headless: true)
        var windows = [first, second]
        let quick = QuickTerminalController {
            let window = try TerminalWindow(app: app, headless: true)
            windows.append(window); return window
        }
        quick.restoreFocus = {}
        defer { quick.stop(); windows.forEach { $0.panes.forEach { $0.terminal.shutdown() }; $0.window?.close() } }
        first.perform(.split)
        XCTAssertEqual(first.panes.count, 2)
        try quick.toggle(); quick.hide()
        let quickID = try XCTUnwrap(quick.terminalWindow?.active?.session.id)
        let overview = AgentOverviewController(source: { windows }) { _, _ in }
        defer { overview.close() }
        XCTAssertEqual(overview.entries.count, 4)
        XCTAssertTrue(overview.entries.contains { $0.row.sessionID == quickID })
        overview.select(sessionID: quickID)
        XCTAssertTrue(overview.showButton.isEnabled)
        XCTAssertTrue(overview.table.nextKeyView === overview.showButton)
        XCTAssertTrue(overview.showButton.nextKeyView === overview.reclaimButton)
        XCTAssertTrue(overview.reclaimButton.accessibilityHelp()?.contains("Does not stop") == true)
    }

    func testRowsKeepHostControlApartFromProgramReports() throws {
        let session = try TerminalSession(headless: true)
        defer { try? session.close() }
        let idle = AgentOverviewRow(sessionID: session.id, snapshot: try session.snapshot())
        XCTAssertEqual(idle.controller, "Human")
        XCTAssertFalse(idle.agentControlled)
        XCTAssertNil(idle.programStatus)
        XCTAssertEqual(idle.state, "Running")

        let lease = try session.acquireControl(actor: "test-agent")
        // A program forges a status naming another controller, and plain output imitates one.
        _ = try session.call("feed", ["text": "\u{1b}]771;{\"status\":{\"text\":\"Controlled by impostor\",\"tone\":\"info\"},\"mark\":\"busy\"}\u{7}\u{1b}]7;file:///tmp\u{7}Agent: evil\r\n"])
        let leased = AgentOverviewRow(sessionID: session.id, snapshot: try session.snapshot())
        XCTAssertEqual(leased.controller, "Agent: test-agent")
        XCTAssertTrue(leased.agentControlled)
        XCTAssertEqual(leased.programStatus, "busy · Controlled by impostor")
        XCTAssertEqual(leased.shellDirectory, "/tmp")

        try session.releaseControl(lease)
        XCTAssertEqual(AgentOverviewRow(sessionID: session.id, snapshot: try session.snapshot()).controller, "Human")
    }

    func testTerminalTextAloneChangesNothing() throws {
        let session = try TerminalSession(headless: true)
        defer { try? session.close() }
        let before = AgentOverviewRow(sessionID: session.id, snapshot: try session.snapshot())
        _ = try session.call("feed", ["text": "Controlled by agent · busy 50%\r\n/tmp\r\n"])
        let after = AgentOverviewRow(sessionID: session.id, snapshot: try session.snapshot())
        XCTAssertEqual(after.controller, before.controller)
        XCTAssertEqual(after.programStatus, before.programStatus)
        XCTAssertEqual(after.shellDirectory, before.shellDirectory)
    }

    @MainActor func testAttentionNavigationUsesHostApprovalThenReportedWaitAndFailure() throws {
        _ = NSApplication.shared
        let window = try TerminalWindow(app: AkittyApplication(), headless: true)
        for _ in 0..<3 { try window.newTab() }
        let terminals = window.panes.map(\.terminal)
        defer { terminals.forEach { $0.shutdown() } }
        let requests = AgentRequests(source: { terminals })
        requests.report(agent: "grok", event: "session_start", sessionID: "wait", in: terminals[1])
        requests.reportActivity(agent: "codex", event: "working", sessionID: "done", in: terminals[0])
        requests.reportActivity(agent: "codex", event: "done", sessionID: "done", in: terminals[0])
        requests.reportActivity(agent: "grok", event: "waiting", sessionID: "wait", in: terminals[1])
        requests.reportActivity(agent: "grok", event: "done", sessionID: "earlier", in: terminals[1])
        requests.reportActivity(agent: "grok", event: "working", sessionID: "earlier", in: terminals[1])
        requests.reportActivity(agent: "kimi", event: "error", sessionID: "fail", in: terminals[2])
        var pending = true
        var shown: [UInt64] = []
        let overview = AgentOverviewController(source: { [window] }, pending: { id in
            pending && id == terminals[3].session.id ? (1, 12) : nil
        }) { _, terminal in shown.append(terminal.session.id) }
        defer { overview.close() }

        XCTAssertEqual(overview.entries.map(\.row.attention), [.completed, .waiting, .failed, .approval])
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(shown.last, terminals[3].session.id)
        XCTAssertEqual(overview.table.selectedRow, 3)
        pending = false
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(shown.last, terminals[1].session.id)
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(shown.last, terminals[2].session.id)
        XCTAssertFalse(terminals[2].agentAttention.unread)
        XCTAssertTrue(terminals[0].agentAttention.unread)
        requests.reportActivity(agent: "grok", event: "working", sessionID: "wait", in: terminals[1])
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(shown.last, terminals[0].session.id)
        XCTAssertFalse(terminals[0].agentAttention.unread)
        XCTAssertFalse(overview.showNextNeedingAttention(nil))
        requests.report(agent: "grok", event: "session_end", sessionID: "wait", in: terminals[1])
        requests.reportActivity(agent: "grok", event: "waiting", sessionID: "wait", in: terminals[1])
        XCTAssertNil(terminals[1].agentAttention.kind, "a late report must not reopen a finished conversation")
    }

    @MainActor func testNextAttentionPrefersAnAttachedApprovalToAnOlderQueuedPane() throws {
        _ = NSApplication.shared
        let window = try TerminalWindow(app: AkittyApplication(), headless: true)
        try window.newTab()
        let terminals = window.panes.map(\.terminal)
        defer { terminals.forEach { $0.shutdown() } }
        var selected: UInt64?
        let overview = AgentOverviewController(source: { [window] }, pending: { id in
            (1, id == terminals[0].session.id ? 20 : 10)
        }, hasPresentedApproval: { id in id == terminals[1].session.id }) { _, terminal in
            selected = terminal.session.id
        }
        overview.select(sessionID: terminals[0].session.id)
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(selected, terminals[1].session.id)
        XCTAssertEqual(overview.table.selectedRow, 1)
    }

    @MainActor func testWorkspaceSearchMatchesWholePaneAndTerminalNumbers() {
        _ = NSApplication.shared
        let search = NSSearchField()
        let local = WorkspaceTarget(host: nil, name: "project")
        let remote = WorkspaceTarget(host: "compute", name: "project")
        let rows = [
            AgentOverviewRow(sessionID: 1, snapshot: nil, workspace: local, workspacePane: 1),
            AgentOverviewRow(sessionID: 10, snapshot: nil, workspace: local, workspacePane: 10, paneLabel: "Pane 1"),
            AgentOverviewRow(sessionID: 2, snapshot: nil, workspace: remote, workspacePane: 1, paneLabel: "API tests"),
            AgentOverviewRow(sessionID: 9, snapshot: nil, agentSession: "Terminal 1", taskLabel: "Pane 1"),
        ]
        for (query, ids): (String, [UInt64]) in [("  pane 1 ", [1, 2]), ("PROJECT · Pane 1", [1]),
                                                  ("compute", [2]), ("Terminal 1", [1]), ("pane 10", [10]), ("api tests", [2]),
                                                  (rows[2].terminalLabel, [2]), ("[Pane 1]", [10]),
                                                  ("Pane 1 [API tests]", [2]), ("project @ compute · Pane 1 [API tests]", [2]),
                                                  ("[Pane 1] · Workspace · project · Pane 10", [10])] {
            search.stringValue = query
            XCTAssertEqual(rows.filter { $0.matches(AgentRowSearch(search)) }.map(\.sessionID), ids, query)
        }
    }

    @MainActor func testSearchScopesAttentionAndClearsStaleSelectionWithoutBlockingGlobalShortcut() throws {
        _ = NSApplication.shared
        let window = try TerminalWindow(app: AkittyApplication(), headless: true)
        try window.newTab()
        let terminals = window.panes.map(\.terminal)
        let a = terminals[0].session.id, b = terminals[1].session.id
        var shown: [UInt64] = []
        let overview = AgentOverviewController(source: { [window] }, pending: { id in
            (1, id == a ? 20 : 10)
        }, agentSession: { $0 == a ? "Claude Code · first" : "Codex · second" }) { _, pane in
            shown.append(pane.session.id)
        }
        defer { overview.close(); terminals.forEach { $0.shutdown() } }
        overview.select(sessionID: a)
        XCTAssertTrue(AgentAccessibilityAuditTests.elements(of: try XCTUnwrap(overview.window)).contains {
            $0.label == "Find workspace, pane label, terminal, reported agent or state"
        })
        overview.search.stringValue = "codex · second"
        overview.refresh()
        XCTAssertEqual(overview.entries.map(\.row.sessionID), [b])
        XCTAssertEqual(overview.table.selectedRow, -1)
        XCTAssertFalse(overview.showButton.isEnabled)
        overview.showSelected(nil)
        XCTAssertTrue(shown.isEmpty)
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertTrue(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(shown, [b, b])
        overview.search.stringValue = String(repeating: "x", count: 1024)
        XCTAssertFalse(overview.showNextNeedingAttention(nil))
        XCTAssertEqual(overview.search.stringValue.count, 128)
        XCTAssertTrue(overview.showNextAcrossAllPanes())
        XCTAssertEqual(shown, [b, b, a])
        XCTAssertEqual(overview.search.stringValue.count, 128)
        XCTAssertEqual(overview.table.selectedRow, -1)
    }

    @MainActor func testResumeButtonIsDisabledWithoutAConversationOffer() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let window = try app.createTerminalWindow(headless: true)
        defer { app.agentOverview?.close(); window.window?.close() }
        let terminal = try XCTUnwrap(window.active)
        app.showAgentOverview(nil)
        let overview = try XCTUnwrap(app.agentOverview)
        XCTAssertFalse(overview.resumeButton.isEnabled)
        overview.select(sessionID: terminal.session.id)
        XCTAssertFalse(overview.resumeButton.isEnabled)
        let conversation = AgentConversation(agent: "codex", sessionID: "chosen", reported: 123)
        app.agentRequests.offerResume(conversation, in: terminal)
        overview.refresh()
        XCTAssertTrue(overview.resumeButton.isEnabled)
        app.agentRequests.report(agent: "codex", event: "session_start", sessionID: "new", in: terminal)
        overview.refresh()
        XCTAssertFalse(overview.resumeButton.isEnabled)
    }

    @MainActor private func waitUntil(_ controller: TerminalWindow, timeout: TimeInterval = 3, until predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            controller.panes.forEach { $0.terminal.poll() }
            try await Task.sleep(nanoseconds: 20_000_000)
            if predicate() { return }
        }
        XCTFail("timed out")
    }

    @MainActor func testPaletteCommandAndMenuOpenTheOverview() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let controller = try TerminalWindow(app: app, headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() }; app.agentOverview?.close() }
        XCTAssertNil(app.agentOverview)
        controller.perform(.agentOverview)
        let overview = try XCTUnwrap(app.agentOverview)
        XCTAssertTrue(overview.window?.isVisible == true)
        controller.perform(.agentOverview)
        XCTAssertTrue(app.agentOverview === overview, "reopening reuses the one overview window")
        app.makeMenu()
        let item = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Window" }?.items.first { $0.title == "Agent Overview" }
        XCTAssertEqual(item?.keyEquivalent, "a")
        XCTAssertEqual(item?.keyEquivalentModifierMask, [.command, .option])
    }

    @MainActor func testCommandWClosesOverviewWithoutClosingTerminal() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let terminal = try TerminalWindow(app: app, headless: true)
        defer { terminal.panes.forEach { $0.terminal.shutdown() }; app.agentOverview?.close() }
        app.showAgentOverview(nil)
        let window = try XCTUnwrap(app.agentOverview?.window)
        XCTAssertTrue(window.isVisible)
        app.perform(.closePane, in: window, sender: NSMenuItem())
        XCTAssertFalse(window.isVisible, "Command-W closes the focused utility window")
        XCTAssertEqual(terminal.panes.count, 1)
        XCTAssertNotNil(try terminal.panes[0].terminal.session.snapshot())
    }

    @MainActor func testOverviewListsEveryPaneShowsAndReclaims() async throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        defer { controller.panes.forEach { $0.terminal.shutdown() } }
        let first = try XCTUnwrap(controller.panes.first?.terminal)
        try controller.newTab()
        XCTAssertEqual(controller.panes.count, 2)
        _ = try first.session.acquireControl(actor: "test-agent")
        try await waitUntil(controller) { first.snapshot?.control?.agent == true }

        var shown: [UInt64] = []
        let overview = AgentOverviewController(source: { [controller] }) { window, terminal in shown.append(terminal.session.id); window.focus(terminal) }
        defer { overview.close() }
        XCTAssertEqual(overview.entries.map(\.row.sessionID), controller.panes.map(\.terminal.session.id))
        XCTAssertEqual(overview.table.numberOfRows, 2)
        XCTAssertFalse(overview.showButton.isEnabled)

        // The human pane offers no reclaim.
        overview.select(sessionID: controller.panes[1].terminal.session.id)
        XCTAssertTrue(overview.showButton.isEnabled)
        XCTAssertFalse(overview.reclaimButton.isEnabled)

        overview.select(sessionID: first.session.id)
        XCTAssertTrue(overview.reclaimButton.isEnabled)
        overview.showSelected(nil)
        XCTAssertEqual(shown, [first.session.id])
        XCTAssertTrue((controller.tabs.selectedTabViewItem?.view as? NSSplitView)?.arrangedSubviews.contains { ($0 as? TerminalPane)?.terminal === first } == true)

        overview.reclaimSelected(nil)
        try await waitUntil(controller) { first.snapshot?.control?.agent == false }
        overview.refresh()
        XCTAssertEqual(overview.entries.first?.row.controller, "Human")
        XCTAssertFalse(overview.reclaimButton.isEnabled)
        let audit = try JSONSerialization.jsonObject(with: first.session.controlAudit()) as! [String: Any]
        XCTAssertTrue((audit["events"] as! [[String: Any]]).contains { $0["event"] as? String == "human_reclaimed" })
    }
}
