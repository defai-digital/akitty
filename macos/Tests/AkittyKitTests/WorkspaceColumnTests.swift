import AppKit
import XCTest
@testable import AkittyKit

final class WorkspaceColumnTests: XCTestCase {
    private typealias Layout = WorkspaceLayout
    private typealias Tab = WorkspaceLayout.Tab

    func testClosingColumnsRetainsOnlyLiveRowsAndResetsSingletons() throws {
        let tab = Tab(panes: [1, 4, 2, 3], focused: 4, weights: [2, 5], rowWeights: [[5, 2], [3, 7]])
        let layout = Layout(selected: 4, tabs: [tab])
        let single = try XCTUnwrap(layout.removingPanes([1, 4]))
        XCTAssertEqual(single.tabs, [Tab(panes: [2, 3], focused: 2, weights: [1], rowWeights: [[3, 7]])])
        let split = try XCTUnwrap(single.addingPane(5, relativeTo: 2, placement: .split))
        XCTAssertEqual(split.tabs, [Tab(panes: [2, 3, 5], focused: 5, weights: [1, 1], rowWeights: [[3, 7], [1]])])
        XCTAssertEqual(split.removingPanes([3, 2])?.tabs, [Tab(panes: [5], focused: 5, weights: [1])])
        XCTAssertEqual(layout.removingPanes([4, 3])?.tabs, [Tab(panes: [1, 2], focused: 2, weights: [2, 5])])
        for ids: [UInt32] in [[], [1, 1], [5], [1, 2, 3, 4]] { XCTAssertNil(layout.removingPanes(ids)) }
        let other = Tab(panes: [5], focused: 5, weights: [1])
        let last = Tab(panes: [6], focused: 6, weights: [1])
        let grouped = Layout(selected: 5, tabs: [tab, other, last])
        XCTAssertEqual(grouped.removingPanes([5])?.selected, 6)
        XCTAssertEqual(grouped.removingPanes([5, 6, 4])?.selected, 2)
        for widths: [UInt32] in [[], [1], [1, 1, 1]] {
            let invalid = Tab(panes: [1, 2], focused: 1, weights: widths)
            XCTAssertFalse(WorkspaceStarter.three.accepts(.init(selected: 1, tabs: [invalid, .init(panes: [3], focused: 3, weights: [1])])))
        }
    }

    func testAddingRowsPreservesWidthsAndRejectsAmbiguousGeometry() throws {
        let initial = Layout(selected: 2, tabs: [Tab(panes: [1, 2, 3], focused: 2, weights: [3, 6], rowWeights: [[4, 7], [1]])])
        let below = try XCTUnwrap(initial.addingPane(4, relativeTo: 1, placement: .below))
        let split = try XCTUnwrap(below.addingPane(5, relativeTo: 1, placement: .split))
        XCTAssertEqual(split.tabs, [Tab(panes: [1, 4, 2, 3, 5], focused: 5, weights: [3, 6, 5], rowWeights: [[4, 6, 7], [1], [1]])])
        XCTAssertEqual(split.tabs.first?.columnRanges, [0..<3, 3..<4, 4..<5])
        let raw = try JSONEncoder().encode(split)
        XCTAssertTrue(String(decoding: raw, as: UTF8.self).contains("row_weights"))
        XCTAssertEqual(try JSONDecoder().decode(Layout.self, from: raw), split)
        XCTAssertNil(split.addingPane(2, relativeTo: 1, placement: .below))
        XCTAssertNil(split.addingPane(6, relativeTo: 0, placement: .below))
        let invalid: [[[UInt32]]] = [[], [[1], [1]], [[2], [1, 1]], [[1, 1, 1], []], [[0, 2], [1]],
                                    [[1, 1_000_001], [1]], [[1, 1], [1, 1]], [[1, 1, 1]]]
        for rows in invalid {
            let bad = Layout(selected: 2, tabs: [Tab(panes: [1, 2, 3], focused: 2, weights: [3, 6], rowWeights: rows)])
            XCTAssertThrowsError(try bad.validate())
            XCTAssertNil(bad.movingSelectedPane(.newTab))
            XCTAssertNil(bad.addingPane(4, relativeTo: 1, placement: .below))
        }
    }

    func testMovingBetweenStackedTabsKeepsBothSetsOfWeights() throws {
        let source = Tab(panes: [1, 2, 3, 4], focused: 1, weights: [6, 4], rowWeights: [[2, 3, 4], [1]])
        let target = Tab(panes: [5, 7, 6], focused: 6, weights: [3, 8], rowWeights: [[4, 6], [1]])
        let moved = try XCTUnwrap(Layout(selected: 1, tabs: [source, target]).movingSelectedPane(.right))
        XCTAssertEqual(moved.tabs[0], Tab(panes: [2, 3, 4], focused: 2, weights: [6, 4], rowWeights: [[3, 4], [1]]))
        XCTAssertEqual(moved.tabs[1], Tab(panes: [5, 7, 6, 1], focused: 1, weights: [3, 8, 6], rowWeights: [[4, 6], [1], [1]]))
        let added = try XCTUnwrap(moved.addingPane(8, relativeTo: 2, placement: .below))
        XCTAssertNil(added.addingPane(9, relativeTo: 2, placement: .below))
        let returned = try XCTUnwrap(added.movingSelectedPane(.newTab))
        XCTAssertEqual(returned.tabs[0], Tab(panes: [2, 3, 4], focused: 3, weights: [6, 4], rowWeights: [[3, 4], [1]]))
        XCTAssertEqual(returned.tabs[1], Tab(panes: [8], focused: 8, weights: [1]))
        XCTAssertEqual(returned.tabs[2], moved.tabs[1])
    }

    func testAllEightPaneColumnPatternsKeepEveryShellOnMovingEachPane() throws {
        for mask in 0..<128 {
            var layout = Layout(selected: 1, tabs: [.init(panes: [1], focused: 1, weights: [1])])
            for id in UInt32(2)...8 {
                let placement: WorkspacePlacement = mask & (1 << (id - 2)) == 0 ? .below : .split
                layout = try XCTUnwrap(layout.addingPane(id, relativeTo: id - 1, placement: placement))
            }
            let tab = layout.tabs[0]
            for id in tab.panes {
                let start = Layout(selected: id, tabs: [Tab(panes: tab.panes, focused: id, weights: tab.weights, rowWeights: tab.rowWeights)])
                let moved = try XCTUnwrap(start.movingSelectedPane(.newTab))
                XCTAssertEqual(moved.tabs[0].panes, tab.panes.filter { $0 != id })
                XCTAssertEqual(moved.tabs[0].focused, id == 8 ? 7 : id + 1)
                let merged = try XCTUnwrap(moved.movingSelectedPane(.left))
                XCTAssertEqual(merged.tabs.count, 1)
                XCTAssertEqual(merged.tabs[0].panes, moved.tabs[0].panes + [id])
                XCTAssertEqual(merged.tabs[0].focused, id)
            }
        }
    }
}

extension WorkspaceTests {
    @MainActor func testStackedDividersKeepEarlierRowsInPlaceWhenRestoringThreeToEightPanes() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        for (index, initial) in [[UInt32(2), 5, 3], [5, 6, 4, 7], [3, 7, 5, 2, 6, 8, 4, 5]].enumerated() {
            let group = try await client.open(.init(host: nil, name: "rows-\(index)"), create: true,
                directory: nil, instance: nil, allowRequests: false, preferences: .init())
            let first = try XCTUnwrap(group.sessions.first)
            let writer = try XCTUnwrap(first.workspacePane?.attachment)
            let start = try XCTUnwrap(group.layout)
            let opening = try await Task.detached {
                var sessions = [first], layout = start
                for _ in initial.dropFirst() {
                    let added = try writer.add(relativeTo: layout.selected, placement: .below, layout: layout)
                    layout = added.layout
                    sessions.append(added.session)
                }
                let tab = WorkspaceLayout.Tab(panes: layout.ids, focused: 2, weights: [1], rowWeights: [initial])
                let saved = WorkspaceLayout(selected: 2, tabs: [tab])
                try writer.save(saved)
                return WorkspaceOpening(layout: saved, sessions: sessions)
            }.value
            let owner = try app.mountWorkspace(opening)
            let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
            let column = try XCTUnwrap(root.arrangedSubviews.first as? WorkspaceSplitView)
            let ids = try XCTUnwrap(opening.layout?.ids)
            let priorities = ids.indices.map { column.holdingPriorityForSubview(at: $0) }
            let wide: [UInt32] = [10] + initial.dropFirst().map { _ in UInt32(1) }
            for (pass, heights) in [initial, Array(initial.reversed()), wide, Array(wide.reversed()), initial].enumerated() {
                let tab = WorkspaceLayout.Tab(panes: ids, focused: 2, weights: [1], rowWeights: [heights])
                if pass > 0 {
                    root.apply(tab)
                    owner.window?.setContentSize(NSSize(width: 875 + pass * 13, height: 530 + pass * 51))
                }
                owner.window?.layoutIfNeeded()
                let available = column.bounds.height - column.dividerThickness * CGFloat(heights.count - 1)
                XCTAssertGreaterThan(available, 300)
                XCTAssertEqual(column.arrangedSubviews.count, heights.count)
                for (view, weight) in zip(column.arrangedSubviews, heights) {
                    XCTAssertEqual(view.frame.height, available * CGFloat(weight) / CGFloat(heights.reduce(0, +)),
                                   accuracy: 1, "Pass \(pass), shares \(heights)")
                }
                XCTAssertEqual(ids.indices.map { column.holdingPriorityForSubview(at: $0) }, priorities)
                XCTAssertEqual(owner.workspaceLayout()?.tabs, [tab])
            }
            _ = try await Task.detached { try first.endWorkspace() }.value
            owner.window?.close()
        }
    }

    @MainActor func testStackedEditsRespectFocusAndDividerChangesMadeWhileWaitingForTheHelper() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "focus"), create: true, directory: nil,
            instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 3)
        let host = try XCTUnwrap(owner.window)
        let first = try XCTUnwrap(owner.active)
        let root = try XCTUnwrap(first.tabSplit)
        owner.splitWorkspaceBelow()
        XCTAssertTrue(owner.workspaceEditing)
        root.setPosition((root.bounds.width - root.dividerThickness) * 0.32, ofDividerAt: 0)
        host.layoutIfNeeded()
        owner.focusAdjacentPane(1)
        let second = try XCTUnwrap(owner.active)
        owner.selectTab(at: 1)
        let third = try XCTUnwrap(owner.active)
        try await waitForLayout(owner, count: 4)
        XCTAssertTrue(owner.active === third && host.firstResponder === third)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.focused), [2, 3])
        owner.selectTab(at: 0)
        XCTAssertTrue(owner.active === second)
        XCTAssertEqual(try XCTUnwrap(root.arrangedSubviews.first).frame.width,
                       (root.bounds.width - root.dividerThickness) * 0.32, accuracy: 1)
        owner.focus(first)
        owner.splitWorkspaceBelow()
        XCTAssertTrue(owner.workspaceEditing)
        owner.showFind(second); owner.findQuery = "keep typing"
        let editor = try XCTUnwrap(owner.findBar.field.currentEditor())
        try await waitForLayout(owner, count: 5)
        XCTAssertTrue(host.firstResponder === editor && owner.active === second)
        XCTAssertEqual(owner.findQuery, "keep typing")
        XCTAssertEqual(owner.workspaceLayout()?.ids, [1, 5, 4, 2, 3])
        owner.closeFind()
        owner.focus(first)
        owner.perform(.newTab)
        XCTAssertTrue(owner.workspaceEditing)
        owner.selectTab(at: 1)
        try await waitForLayout(owner, count: 6)
        XCTAssertTrue(owner.active === third && host.firstResponder === third)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 5, 4, 2], [6], [3]])
        // Hold the transport while the confirmed close is pending. The
        // later choice of another tab must outlive the helper's reply.
        let changes = try XCTUnwrap(first.session.workspacePane?.attachment.changes)
        let release = DispatchSemaphore(value: 0)
        changes.async { _ = release.wait(timeout: .now() + 10) }
        defer { release.signal() }
        owner.focus(first)
        owner.perform(.closePane)
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        for _ in 0..<100 where !owner.workspaceEditing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(owner.workspaceEditing)
        owner.selectTab(at: 2)
        owner.showFind(third)
        let otherEditor = try XCTUnwrap(owner.findBar.field.currentEditor())
        release.signal()
        try await waitForLayout(owner, count: 5)
        XCTAssertTrue(host.firstResponder === otherEditor && owner.active === third)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[5, 4, 2], [6], [3]])
        owner.closeFind()
        owner.closeTab(owner.tabs.tabViewItem(at: 0))
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(owner, count: 2)
        XCTAssertTrue(owner.active === third)
        XCTAssertEqual(owner.workspaceLayout()?.ids, [6, 3])
        let session = third.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspaceResizingPreservesOnePointDividerEditsOnBothAxesBeforeSaving() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let opening = try await client.open(.init(host: nil, name: "grid-resize"), create: true, directory: nil,
            instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.mountWorkspace(opening)
        let window = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 3)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 4)
        let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        let column = try XCTUnwrap(root.arrangedSubviews.first as? WorkspaceSplitView)
        let first = try XCTUnwrap(column.arrangedSubviews.first)
        let tab = WorkspaceLayout.Tab(panes: [1, 4, 2], focused: 4, weights: [7, 3], rowWeights: [[1, 4], [1]])
        root.apply(tab)
        window.layoutIfNeeded()
        let size = try XCTUnwrap(window.contentView).bounds.size
        let width = column.frame.width, height = first.frame.height
        root.setPosition(width - 1, ofDividerAt: 0)
        column.setPosition(height + 1, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(column.frame.width, width - 1, accuracy: 0.01)
        XCTAssertEqual(first.frame.height, height + 1, accuracy: 0.01)
        // The resize precedes the coalesced save, without capture in between.
        // Width alone must not undo the row edit in the nested split.
        window.setContentSize(NSSize(width: 789, height: size.height))
        window.layoutIfNeeded()
        XCTAssertEqual(first.frame.height, height + 1, accuracy: 0.01)
        window.setContentSize(NSSize(width: 789, height: 561))
        window.layoutIfNeeded()
        let changed = try XCTUnwrap(owner.workspaceLayout()?.tabs.first)
        XCTAssertNotEqual(changed.weights, tab.weights)
        XCTAssertNotEqual(changed.rowWeights, tab.rowWeights)
        for i in 0..<6 {
            window.setContentSize(NSSize(width: 712 + i * 53, height: 582 + i * 17))
            window.layoutIfNeeded()
            owner.selectTab(at: 1)
            owner.selectTab(at: 0)
            window.layoutIfNeeded()
            XCTAssertEqual(owner.workspaceLayout()?.tabs.first, changed)
        }
        window.setContentSize(size)
        window.layoutIfNeeded()
        XCTAssertEqual(column.frame.width, width - 1, accuracy: 0.01)
        XCTAssertEqual(first.frame.height, height + 1, accuracy: 0.01)
        let session = try XCTUnwrap(owner.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testStackedDividersRecoverAfterAnUnmeasurableLayoutPass() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let opening = try await client.open(.init(host: nil, name: "narrow"), create: true, directory: nil,
            instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.showWorkspaceTerminal(opening)
        try await waitForLayout(owner, count: 3)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 4)
        let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        let column = try XCTUnwrap(root.arrangedSubviews.first as? WorkspaceSplitView)
        let tab = WorkspaceLayout.Tab(panes: [1, 4, 2], focused: 4, weights: [7, 3], rowWeights: [[1, 4], [1]])
        let size = root.frame.size
        root.setFrameSize(.zero)
        root.apply(tab)
        root.setFrameSize(size)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(root.capture(focused: 4, selected: true), tab)
        XCTAssertEqual(column.frame.width, (size.width - root.dividerThickness) * 0.7, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(column.arrangedSubviews.first).frame.height,
                       (column.bounds.height - column.dividerThickness) * 0.2, accuracy: 1)
        let lower = try XCTUnwrap(column.terminalPanes.last?.terminal)
        XCTAssertThrowsError(try owner.splitPane(containing: lower)) {
            XCTAssertTrue($0.localizedDescription.contains("persistent workspace"))
        }
        owner.showFind(lower)
        let editor = try XCTUnwrap(owner.findBar.field.currentEditor())
        XCTAssertTrue(owner.moveWorkspacePane(.newTab))
        XCTAssertTrue(owner.window?.firstResponder === editor)
        XCTAssertTrue(owner.active === lower)
        XCTAssertEqual(owner.panes.map(\.veil.state), [.dimmed, .dimmed, .plain, .plain])
        XCTAssertTrue(owner.moveWorkspacePane(.left))
        XCTAssertTrue(owner.window?.firstResponder === editor)
        XCTAssertEqual(owner.panes.map(\.veil.state), [.dimmed, .dimmed, .focused, .plain])
        XCTAssertNil(owner.workspaceLayout()?.tabs.first?.rowWeights)
        let session = lower.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testStackedColumnsRestoreBothAxesFocusAndEveryOriginalShell() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "columns")
        let group = try await client.open(target, create: true, directory: nil, instance: nil,
                                          allowRequests: false, preferences: .init())
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 1)
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        let shell = NSMenu(title: "Shell")
        let commands = WorkspacePaneMenu { owner }
        shell.delegate = commands; shell.addItem(commands.splitBelow)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        root.setPosition((root.bounds.width - root.dividerThickness) * 0.37, ofDividerAt: 0)
        owner.window?.layoutIfNeeded()
        shell.delegate?.menuNeedsUpdate?(shell); shell.update()
        XCTAssertTrue(commands.splitBelow.isEnabled)
        owner.focusAdjacentPane(-1)
        XCTAssertFalse(commands.validateMenuItem(commands.splitBelow))
        shell.performActionForItem(at: 0)
        XCTAssertFalse(owner.workspaceEditing)
        shell.delegate?.menuNeedsUpdate?(shell); shell.update()
        shell.performActionForItem(at: 0)
        try await waitForLayout(owner, count: 3)
        XCTAssertEqual(owner.workspaceLayout()?.ids, [1, 3, 2])
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        func checkLabel(_ window: TerminalWindow, _ id: UInt32) throws {
            let view = try XCTUnwrap(window.active)
            XCTAssertEqual(view.session.workspacePane?.id, id)
            XCTAssertTrue(window.window?.firstResponder === view)
            XCTAssertEqual(view.accessibilityLabel(), "Pane \(id), local workspace columns")
            XCTAssertTrue(window.window?.firstResponder === view)
        }
        for id: UInt32 in [3, 2, 1] {
            try checkLabel(owner, id)
            owner.perform(.nextPane)
        }
        owner.focusAdjacentPane(1)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 2)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 4)
        XCTAssertEqual(owner.workspaceLayout()?.ids, [1, 3, 2, 4])
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 4)
        let ratios: [CGFloat] = [0.26, 0.72]
        func checkGrid(_ split: WorkspaceSplitView, setDividers: Bool) throws {
            XCTAssertTrue(split.isVertical)
            XCTAssertEqual(split.arrangedSubviews.count, 2)
            let left = try XCTUnwrap(split.arrangedSubviews.first)
            XCTAssertEqual(left.frame.width, (split.bounds.width - split.dividerThickness) * 0.37, accuracy: 1)
            for (view, ratio) in zip(split.arrangedSubviews, ratios) {
                let column = try XCTUnwrap(view as? WorkspaceSplitView)
                XCTAssertFalse(column.isVertical)
                XCTAssertEqual(column.terminalPanes.count, 2)
                let height = column.bounds.height - column.dividerThickness
                XCTAssertGreaterThan(height, 100)
                if setDividers { column.setPosition(height * ratio, ofDividerAt: 0); column.window?.layoutIfNeeded() }
                let first = try XCTUnwrap(column.terminalPanes.first)
                let last = try XCTUnwrap(column.terminalPanes.last)
                XCTAssertTrue(first.terminal.tabSplit === split && last.terminal.tabSplit === split)
                XCTAssertGreaterThan(first.convert(first.bounds, to: nil).midY, last.convert(last.bounds, to: nil).midY)
                XCTAssertEqual(first.frame.height, height * ratio, accuracy: 1)
                XCTAssertEqual(last.frame.height, height * (1 - ratio), accuracy: 1)
            }
        }
        try checkGrid(root, setDividers: true)
        owner.focusAdjacentPane(-1); owner.focusAdjacentPane(-1)
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        owner.perform(.newTab)
        try await waitForLayout(owner, count: 5)
        let saved = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(saved.tabs.map(\.focused), [3, 5])
        var pids: [UInt32: Int] = [:]
        for pane in owner.panes {
            let id = try XCTUnwrap(pane.terminal.session.workspacePane?.id)
            pane.terminal.send("printf '\\nworkspace-pid=%d\\n' \"$$\"\r")
            let screen = try await waitForScreen(pane.terminal) { Self.pid($0) != nil }
            pids[id] = try XCTUnwrap(Self.pid(screen))
        }
        XCTAssertEqual(Set(pids.values).count, 5)
        owner.window?.close()
        var detached = false
        for _ in 0..<200 where !detached {
            detached = try await client.list(host: nil).contains { $0.workspace_id == identity && !$0.attached }
            if !detached { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(detached)
        let opening = try await client.open(target, create: false, directory: nil, instance: nil,
                                            workspaceID: identity, allowRequests: false, preferences: .init())
        XCTAssertEqual(opening.layout, saved)
        let restored = try app.showWorkspaceTerminal(opening)
        try await waitForLayout(restored, count: 5)
        XCTAssertEqual(restored.workspaceLayout(), saved)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 5)
        try checkLabel(restored, 5)
        restored.selectTab(at: 0)
        restored.window?.layoutIfNeeded()
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 3)
        try checkLabel(restored, 3)
        try checkGrid(try XCTUnwrap(restored.tabs.selectedTabViewItem?.view as? WorkspaceSplitView), setDividers: false)
        try await checkPtySizesAfterResize(restored, pids: pids)
        for pane in restored.panes {
            let id = try XCTUnwrap(pane.terminal.session.workspacePane?.id)
            let pid = try XCTUnwrap(pids[id])
            pane.terminal.send("printf '\\nrestored=%d\\n' \"$$\"\r")
            _ = try await waitForScreen(pane.terminal) { $0.text.contains("restored=\(pid)") }
        }
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor private func checkPtySizesAfterResize(_ restored: TerminalWindow, pids: [UInt32: Int]) async throws {
        // Changing tabs can remove a view from its window before the
        // coalesced resize runs. Check the kernel's PTY size as well as
        // the host snapshot after both axes have changed several times.
        let window = try XCTUnwrap(restored.window)
        func checkSizes(_ phase: Int, count: Int) async throws -> Set<String> {
            window.layoutIfNeeded()
            let selected = try XCTUnwrap(restored.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
            XCTAssertEqual(selected.terminalPanes.count, count)
            var sizes = Set<String>()
            for pane in selected.terminalPanes {
                let view = pane.terminal
                let id = try XCTUnwrap(view.session.workspacePane?.id)
                let pid = try XCTUnwrap(pids[id])
                let cols = min(512, max(2, Int((view.bounds.width - 16) / view.cellSize.width)))
                let rows = min(256, max(1, min(32768 / cols, Int((view.bounds.height - 16) / view.cellSize.height))))
                _ = try await waitForScreen(view) { $0.cols == cols && $0.rows == rows }
                view.send("printf '\\n\(phase):%d:' \"$$\"; /bin/stty size\r")
                let expected = "\(phase):\(pid):\(rows) \(cols)"
                _ = try await waitForScreen(view) { screen in
                    screen.cols == cols && screen.rows == rows &&
                        screen.lines.contains { $0.trimmingCharacters(in: .whitespaces) == expected }
                }
                sizes.insert("\(rows) \(cols)")
            }
            return sizes
        }
        let initialSizes = try await checkSizes(1, count: 4)
        let savedTab = try XCTUnwrap(restored.workspaceLayout()?.tabs.first)
        for size in [NSSize(width: 790, height: 530), NSSize(width: 980, height: 610)] {
            window.setContentSize(size)
            window.layoutIfNeeded()
            XCTAssertEqual(restored.workspaceLayout()?.tabs.first, savedTab)
        }
        restored.selectTab(at: 1)
        window.setContentSize(NSSize(width: 1120, height: 750))
        _ = try await checkSizes(2, count: 1)
        restored.selectTab(at: 0)
        let finalSizes = try await checkSizes(3, count: 4)
        XCTAssertEqual(finalSizes.count, 4)
        XCTAssertNotEqual(initialSizes, finalSizes)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 3)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.first, savedTab)
    }
}
