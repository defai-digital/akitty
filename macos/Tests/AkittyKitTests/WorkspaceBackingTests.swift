import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testSingleColumnKeepsPendingRowEditAcrossDisplayChangeAfterClosingSibling() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let opening = try await client.open(.init(host: nil, name: "one-column"), create: true, directory: nil,
            instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.mountWorkspace(opening)
        let window = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 3)
        let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 4)
        let column = try XCTUnwrap(root.arrangedSubviews.first as? WorkspaceSplitView)
        let upper = try XCTUnwrap(column.arrangedSubviews.first)
        window.layoutIfNeeded()
        let height = (column.bounds.height - column.dividerThickness) * 0.25
        column.setPosition(height, ofDividerAt: 0)
        window.layoutIfNeeded()
        let firstHeight = upper.frame.height
        root.viewDidChangeBackingProperties()
        window.layoutIfNeeded()
        XCTAssertEqual(upper.frame.height, height, accuracy: 1)

        let sibling = try XCTUnwrap(owner.panes.first { $0.terminal.session.workspacePane?.id == 2 })
        owner.focus(sibling.terminal)
        owner.perform(.closePane)
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(owner, count: 3)
        window.layoutIfNeeded()
        XCTAssertEqual(root.arrangedSubviews.count, 1)
        XCTAssertTrue(root.arrangedSubviews.first === column)
        XCTAssertEqual(upper.frame.height, firstHeight, accuracy: 0.01)
        let size = try XCTUnwrap(window.contentView).bounds.size
        column.setPosition(firstHeight + 1, ofDividerAt: 0)
        window.layoutIfNeeded()
        root.viewDidChangeBackingProperties()
        column.viewDidChangeBackingProperties()
        window.setContentSize(NSSize(width: size.width, height: size.height + 75))
        window.layoutIfNeeded()
        let edited = try XCTUnwrap(owner.workspaceLayout()?.tabs.first)
        XCTAssertEqual(edited.panes, [1, 4])
        XCTAssertEqual(edited.weights, [1])
        window.setContentSize(size)
        window.layoutIfNeeded()
        XCTAssertEqual(upper.frame.height, firstHeight + 1, accuracy: 0.01)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first, edited)
        let session = try XCTUnwrap(owner.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testChangingDisplayScalePreservesWorkspaceColumnsRowsAndResponder() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "grid-displays")
        let opening = try await client.open(target, create: true, directory: nil,
            instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.mountWorkspace(opening)
        let window = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 3)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 4)
        let root = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        let column = try XCTUnwrap(root.arrangedSubviews.first as? WorkspaceSplitView)
        let row = try XCTUnwrap(column.arrangedSubviews.first)
        let original = try XCTUnwrap(window.firstResponder as? TerminalView)
        let tab = WorkspaceLayout.Tab(panes: [1, 4, 2], focused: 4, weights: [7, 13], rowWeights: [[1, 3], [1]])
        window.layoutIfNeeded()
        owner.selectTab(at: 1)
        XCTAssertNil(root.window)
        root.apply(tab)
        owner.selectTab(at: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first, tab)
        // Simulate AppKit snapping both dividers during a backing change.
        // The outer bounds stay fixed and no user dragged a divider.
        let width = column.frame.width, height = row.frame.height
        root.viewDidChangeBackingProperties()
        let right = try XCTUnwrap(root.arrangedSubviews.last)
        let lower = try XCTUnwrap(column.arrangedSubviews.last)
        column.frame.size.width += 0.5
        right.frame.origin.x += 0.5
        right.frame.size.width -= 0.5
        row.frame.size.height += 0.5
        lower.frame.origin.y += 0.5
        lower.frame.size.height -= 0.5
        column.viewDidChangeBackingProperties()
        XCTAssertEqual(column.frame.width, width + 0.5)
        XCTAssertEqual(row.frame.height, height + 0.5)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first, tab)
        window.layoutIfNeeded()
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first, tab)
        XCTAssertEqual(column.frame.width, width, accuracy: 0.01)
        XCTAssertEqual(row.frame.height, height, accuracy: 0.01)
        // A late child notification can also follow the parent's layout.
        root.viewDidChangeBackingProperties()
        row.frame.size.height += 0.5
        lower.frame.origin.y += 0.5
        lower.frame.size.height -= 0.5
        window.layoutIfNeeded()
        column.viewDidChangeBackingProperties()
        window.layoutIfNeeded()
        XCTAssertEqual(row.frame.height, height, accuracy: 0.01)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first, tab)

        // When available, also make AppKit perform a real scale change on
        // the private, invisible window without changing the display settings.
        let screens = NSScreen.screens.filter {
            $0.visibleFrame.width >= window.frame.width && $0.visibleFrame.height >= window.frame.height
        }
        if let start = screens.first(where: { $0.backingScaleFactor == window.backingScaleFactor }),
           let other = screens.first(where: { $0.backingScaleFactor != window.backingScaleFactor }) {
            for screen in [other, start] {
                XCTAssertFalse(window.isVisible)
                window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - window.frame.width / 2,
                                              y: screen.visibleFrame.midY - window.frame.height / 2))
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(window.backingScaleFactor, screen.backingScaleFactor)
                XCTAssertEqual(column.frame.width, (root.bounds.width - root.dividerThickness) * 0.35, accuracy: 1)
                XCTAssertEqual(row.frame.height, (column.bounds.height - column.dividerThickness) * 0.25, accuracy: 1)
                XCTAssertEqual(owner.workspaceLayout()?.tabs.first, tab)
                XCTAssertTrue(window.firstResponder === original)
            }
        }
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        window.close()
        var detached = false
        for _ in 0..<200 where !detached {
            detached = try await client.list(host: nil).contains { $0.workspace_id == identity && !$0.attached }
            if !detached { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(detached)
        let restored = try await client.open(target, create: false, directory: nil, instance: nil,
                                             workspaceID: identity, allowRequests: false, preferences: .init())
        XCTAssertEqual(restored.layout?.tabs.first, tab)
        let again = try app.mountWorkspace(restored)
        let split = try XCTUnwrap(again.tabs.selectedTabViewItem?.view as? WorkspaceSplitView)
        let left = try XCTUnwrap(split.arrangedSubviews.first as? WorkspaceSplitView)
        let upper = try XCTUnwrap(left.arrangedSubviews.first)
        again.window?.layoutIfNeeded()
        // A real edit may be waiting for the coalesced save at the time
        // of the display change. Even one point on either axis must survive.
        let editedWidth = left.frame.width - 1, editedHeight = upper.frame.height + 1
        split.setPosition(editedWidth, ofDividerAt: 0)
        left.setPosition(editedHeight, ofDividerAt: 0)
        again.window?.layoutIfNeeded()
        split.viewDidChangeBackingProperties()
        left.viewDidChangeBackingProperties()
        again.window?.layoutIfNeeded()
        let changed = try XCTUnwrap(again.workspaceLayout()?.tabs.first)
        XCTAssertNotEqual(changed.weights, tab.weights)
        XCTAssertNotEqual(changed.rowWeights, tab.rowWeights)
        XCTAssertEqual(left.frame.width, editedWidth, accuracy: 0.01)
        XCTAssertEqual(upper.frame.height, editedHeight, accuracy: 0.01)
        XCTAssertEqual(again.active?.session.workspacePane?.id, 4)
        let session = try XCTUnwrap(again.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
