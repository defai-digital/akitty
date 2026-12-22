import AppKit
import XCTest
@testable import AkittyKit

final class WorkspacePaneMoveTests: XCTestCase {
    private func tab(_ panes: [UInt32], _ focus: UInt32, _ weights: [UInt32]) -> WorkspaceLayout.Tab {
        .init(panes: panes, focused: focus, weights: weights)
    }

    func testNewTabLeavesFocusWithNextSiblingOrPreviousWhenLast() throws {
        let last = tab([5], 5, [1])
        let input = WorkspaceLayout(selected: 3, tabs: [tab([2, 3, 4], 3, [1, 3, 5]), last])
        let moved = try XCTUnwrap(input.movingSelectedPane(.newTab))
        XCTAssertEqual(moved, WorkspaceLayout(selected: 3, tabs: [tab([2, 4], 4, [1, 5]), tab([3], 3, [1]), last]))
        XCTAssertNil(moved.movingSelectedPane(.newTab))
        let pair = WorkspaceLayout(selected: 4, tabs: [tab([3, 4], 4, [2, 7])])
        XCTAssertEqual(pair.movingSelectedPane(.newTab)?.tabs, [tab([3], 3, [1]), tab([4], 4, [1])])
    }

    func testAdjacentMoveUsesOriginalNeighbourAndKeepsBothSetsOfRatios() throws {
        let last = tab([6], 6, [1])
        let input = WorkspaceLayout(selected: 2, tabs: [tab([1, 2, 3], 2, [1, 3, 5]), tab([4, 5], 4, [1, 4]), last])
        let moved = try XCTUnwrap(input.movingSelectedPane(.right))
        XCTAssertEqual(moved, WorkspaceLayout(selected: 2, tabs: [tab([1, 3], 3, [1, 5]), tab([4, 5, 2], 2, [1, 4, 3]), last]))
        let single = WorkspaceLayout(selected: 1, tabs: [tab([1], 1, [1]), tab([2, 3], 2, [1, 2]), last])
        XCTAssertEqual(single.movingSelectedPane(.right)?.tabs, [tab([2, 3, 1], 1, [1, 2, 2]), last])
        let tail = WorkspaceLayout(selected: 6, tabs: single.tabs)
        XCTAssertEqual(tail.movingSelectedPane(.left)?.tabs, [tab([1], 1, [1]), tab([2, 3, 6], 6, [1, 2, 2])])
        XCTAssertNil(single.movingSelectedPane(.left))
        XCTAssertNil(tail.movingSelectedPane(.right))
    }

    func testMoveRefusesInvalidGeometryAndAcceptsAllEightPanes() throws {
        for bad in [tab([1, 2], 1, [1]), tab([2, 2], 2, [1, 1]), tab([1], 1, [.max])] {
            let invalid = WorkspaceLayout(selected: bad.focused, tabs: [bad, tab([3], 3, [1])])
            for move in WorkspacePaneMove.allCases { XCTAssertNil(invalid.movingSelectedPane(move)) }
        }
        let full = WorkspaceLayout(selected: 8, tabs: [tab(Array(1...7), 4, Array(repeating: 1_000_000, count: 7)), tab([8], 8, [1])])
        let merged = try XCTUnwrap(full.movingSelectedPane(.left))
        XCTAssertEqual(merged.tabs, [tab(Array(1...8), 8, Array(repeating: 1_000_000, count: 8))])
        try merged.validate()
    }
}

extension WorkspaceTests {
    @MainActor func testWorkspaceActivityFollowsAMovedPaneWithoutReportingACompletedTurn() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.first)
        try await waitForLayout(window, count: 1)
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        let worker = try XCTUnwrap(window.active)
        let mark = TabActivity.working(pixels: nil, width: 0, height: 0)
        worker.setAgentActivity(.init(agent: "codex", sessionID: "busy", state: .working))
        XCTAssertEqual(window.tabChips.map(\.activity), [mark])
        XCTAssertTrue(window.moveWorkspacePane(.newTab))
        XCTAssertEqual(window.tabChips.map(\.activity), [.none, mark])
        let sibling = window.panes[0].terminal
        sibling.setAgentActivity(.init(agent: "claude", sessionID: "other", state: .working))
        XCTAssertEqual(window.tabChips.map(\.activity), [mark, mark])
        sibling.setAgentActivity(nil)
        XCTAssertEqual(window.tabChips.map(\.activity), [.finished, mark])
        window.selectTab(at: 0)
        let siblingStatus = window.tabChips[0].activity
        worker.onBell?()
        XCTAssertEqual(window.tabChips.map(\.activity), [siblingStatus, .bell])
        window.selectTab(at: 1)
        XCTAssertTrue(window.moveWorkspacePane(.left))
        XCTAssertEqual(window.tabChips.map(\.activity), [mark])
        worker.setAgentActivity(.init(agent: "codex", sessionID: "busy", state: .waiting))
        XCTAssertEqual(window.tabChips.map(\.activity), [.blocked])
        worker.applySnapshot(.failure(AkittyError.core("Delayed")))
        XCTAssertTrue(window.moveWorkspacePane(.newTab))
        XCTAssertNil(window.tabChips.first?.workspaceSummary)
        XCTAssertEqual(window.tabChips.last?.workspaceSummary?.mark, .stale)
        worker.applySnapshot(.success(nil))
        XCTAssertEqual(window.tabChips.map(\.activity), [.none, .blocked])
    }

    @MainActor func testMovingWithFindReleasesDividerAndSavesBeforeAnUnexpectedDisconnect() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.first)
        let host = try XCTUnwrap(window.window)
        let target = try XCTUnwrap(window.workspace)
        try await waitForLayout(window, count: 1)
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        let split = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        split.setPosition(split.bounds.width * 0.2, ofDividerAt: 0)
        host.layoutIfNeeded()
        let second = try XCTUnwrap(window.active)
        let attachment = try XCTUnwrap(second.session.workspacePane?.attachment)
        window.showFind(second)
        XCTAssertTrue(window.moveWorkspacePane(.newTab))
        let moved = try XCTUnwrap(window.workspaceLayout())
        XCTAssertEqual(moved.tabs.map(\.panes), [[1], [2]])
        let single = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        host.layoutIfNeeded()
        XCTAssertEqual(second.superview?.frame.width, single.bounds.width)
        // Wait through the resize debounce, then drop the writer without
        // allowing the normal detach path to flush a missing save.
        try await Task.sleep(for: .milliseconds(500))
        await withCheckedContinuation { done in attachment.changes.async { done.resume() } }
        attachment.disconnect()
        window.selectTab(at: 0)
        host.layoutIfNeeded()
        XCTAssertEqual(split.arrangedSubviews.count, 1)
        XCTAssertEqual(split.arrangedSubviews.first?.frame.width, split.bounds.width)
        host.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.workspaceLayout(), moved)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspaceMoveKeepsBothSetsOfDividerRatiosAtThePaneLimit() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(window.workspace)
        let host = try XCTUnwrap(window.window)
        try await waitForLayout(window, count: 1)
        for count in 2...8 {
            window.perform(count == 5 ? .newTab : .split)
            try await waitForLayout(window, count: count)
        }
        for index in 0...1 {
            window.selectTab(at: index)
            let split = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
            split.setPosition(split.bounds.width * (index == 0 ? 0.15 : 0.35), ofDividerAt: 0)
            host.layoutIfNeeded()
        }
        window.focus(window.panes[5].terminal)
        let before = try XCTUnwrap(window.workspaceLayout())
        XCTAssertNotEqual(before.tabs[0].weights, before.tabs[1].weights)
        let expected = try XCTUnwrap(before.movingSelectedPane(.left))
        XCTAssertTrue(window.moveWorkspacePane(.left))
        XCTAssertEqual(window.workspaceLayout(), expected)
        XCTAssertEqual(expected.tabs.map(\.panes), [[1, 2, 3, 4, 6], [5, 7, 8]])
        for _ in 0..<4 {
            window.selectTab(at: 1); window.selectTab(at: 0)
            XCTAssertEqual(window.workspaceLayout(), expected)
        }
        host.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.workspaceLayout(), expected)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testMoveWorkspacePaneMenuFollowsTheSelectedSplitWithoutCreatingAShell() async throws {
        _ = NSApplication.shared
        let previous = NSApp.mainMenu
        let (app, _, _) = try await newWorkspace(layouts: true)
        defer { NSApp.mainMenu = previous; app.windows.forEach { $0.window?.close() } }
        app.makeMenu()
        let shell = try XCTUnwrap(NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "Shell" })
        let current = try XCTUnwrap(shell.item(withTitle: "Current Workspace")?.submenu)
        let installed = try XCTUnwrap(current.delegate as? WorkspacePaneMenu)
        XCTAssertTrue(current.item(withTitle: "Move Workspace Pane") === installed.item)
        XCTAssertTrue(current.item(withTitle: "Split Workspace Pane Below") === installed.splitBelow)
        let window = try XCTUnwrap(app.windows.last)
        try await waitForLayout(window, count: 1)
        // A background test process cannot assume it owns macOS keyboard focus.
        var key: TerminalWindow? = window
        let commands = WorkspacePaneMenu { key }
        let parent = NSMenu(title: "Shell")
        parent.delegate = commands; parent.addItem(commands.splitBelow); parent.addItem(commands.item)
        let menu = try XCTUnwrap(commands.item.submenu)
        XCTAssertEqual(menu.items.map(\.title), ["To New Tab", "To Tab on Left", "To Tab on Right"])
        XCTAssertTrue(menu.items.allSatisfy { $0.target === commands && $0.keyEquivalent.isEmpty })
        parent.delegate?.menuNeedsUpdate?(parent); parent.update()
        XCTAssertFalse(commands.item.isEnabled)
        // A pre-column attachment has no negotiated support.
        XCTAssertFalse(commands.splitBelow.isEnabled)
        XCTAssertTrue(menu.items.allSatisfy { !$0.isEnabled })
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        let view = try XCTUnwrap(window.active)
        let previousIDs = window.panes.map(\.terminal.session.id)
        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? WorkspacePaneMove }, WorkspacePaneMove.allCases)
        XCTAssertTrue(window.canMoveWorkspacePane(.newTab))
        XCTAssertEqual(view.session.workspacePane?.id, window.workspaceLayout()?.selected)
        parent.delegate?.menuNeedsUpdate?(parent); parent.update()
        XCTAssertTrue(commands.item.isEnabled)
        XCTAssertEqual(menu.items.map(\.isEnabled), [true, false, false])
        key = nil
        menu.performActionForItem(at: 0)
        key = window
        window.focusAdjacentPane(1)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(window.workspaceLayout()?.tabs.map(\.panes), [[1, 2]])
        window.focusAdjacentPane(1)
        parent.delegate?.menuNeedsUpdate?(parent); parent.update()
        menu.performActionForItem(at: 0)
        XCTAssertTrue(window.active === view)
        XCTAssertEqual(window.workspaceLayout()?.tabs.map(\.panes), [[1], [2]])
        parent.delegate?.menuNeedsUpdate?(parent); parent.update()
        XCTAssertEqual(menu.items.map(\.isEnabled), [false, true, false])
        menu.performActionForItem(at: 1)
        XCTAssertTrue(window.active === view)
        XCTAssertEqual(window.workspaceLayout()?.tabs.map(\.panes), [[1, 2]])
        XCTAssertEqual(window.panes.map(\.terminal.session.id), previousIDs)
    }
}
