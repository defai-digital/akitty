import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testReturningToFindUsesTheNewlyFocusedWorkspaceSplitAcrossAndWithinTabs() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let host = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 1)
        for (index, command) in [NativeCommand.split, .newTab, .split].enumerated() {
            owner.perform(command)
            try await waitForLayout(owner, count: index + 2)
        }
        owner.perform(.previousTab)
        owner.perform(.find)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 2)
        owner.perform(.nextTab)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 4)
        XCTAssertTrue(host.makeFirstResponder(owner.findBar.field))
        owner.perform(.findNext)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 4)
        owner.perform(.previousPane)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 3)
        XCTAssertTrue(host.makeFirstResponder(owner.findBar.field))
        owner.perform(.findPrevious)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        owner.closeFind()
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 3)
        let session = try XCTUnwrap(owner.active).session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testRestoringAnEarlierTabKeepsTheLaterSplitFocusedOnItsLeftPane() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        for (index, command) in [NativeCommand.split, .newTab, .split].enumerated() {
            owner.perform(command)
            try await waitForLayout(owner, count: index + 2)
        }
        owner.perform(.previousPane)
        owner.perform(.previousTab)
        let layout = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(layout.tabs.map(\.focused), [2, 3])
        XCTAssertEqual(layout.selected, 2)
        owner.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.map(\.focused), [2, 3])
        let host = try XCTUnwrap(restored.window)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 2)
        restored.perform(.nextTab)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 3)
        restored.perform(.previousTab)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 2)
        let session = try XCTUnwrap(restored.active).session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspaceMenuCommandsKeepTheAnnouncedPaneWhileFocusMovesToWindowControls() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        owner.perform(.newTab)
        try await waitForLayout(owner, count: 3)
        owner.perform(.previousTab)
        let right = try XCTUnwrap(owner.panes.first { $0.terminal.session.workspacePane?.id == 2 }?.terminal)
        let window = try XCTUnwrap(owner.window)
        XCTAssertTrue(window.firstResponder === right)
        owner.window?.close()

        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let host = try XCTUnwrap(restored.window)
        let bar = try XCTUnwrap(restored.workspaceBar)
        let second = try XCTUnwrap(restored.panes.first { $0.terminal.session.workspacePane?.id == 2 }?.terminal)
        XCTAssertTrue(host.firstResponder === second)
        // A button can take keyboard focus on systems with Keyboard
        // Navigation enabled. Otherwise leave focus on the window itself.
        XCTAssertTrue(host.makeFirstResponder(bar.detach.acceptsFirstResponder ? bar.detach : nil))
        XCTAssertFalse(host.firstResponder is TerminalView)
        restored.refreshPaneFocus(animated: false)
        let spoken = AgentAccessibilityAuditTests.spoken(AgentAccessibilityAuditTests.elements(of: bar))
        XCTAssertTrue(spoken.contains("Pane 2, local workspace native, 3 of 8 panes"), spoken)
        XCTAssertTrue(restored.active === second)
        app.perform(.closePane, in: host, sender: NSMenuItem())
        let sheet = try XCTUnwrap(host.attachedSheet)
        let question = AgentAccessibilityAuditTests.spoken(AgentAccessibilityAuditTests.elements(of: sheet))
        XCTAssertTrue(question.contains("End Pane 2"), question)
        XCTAssertEqual(sheet.defaultButtonCell?.title, "Cancel")
        host.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        for _ in 0..<100 where host.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(restored.panes.count, 3)
        XCTAssertTrue(host.makeFirstResponder(nil))
        restored.perform(.find)
        XCTAssertTrue(restored.findBarVisible)
        XCTAssertTrue(restored.focusedTerminal === second)
        restored.closeFind()
        XCTAssertTrue(host.firstResponder === second)
        XCTAssertTrue(host.makeFirstResponder(nil))
        restored.perform(.nextPane)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 1)
        restored.perform(.nextTab)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 3)
        restored.perform(.previousTab)
        XCTAssertEqual((host.firstResponder as? TerminalView)?.session.workspacePane?.id, 1)
        let session = second.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
