// Only the private test host is interrupted. No installed app, shell
// integration, saved preferences or local review service participates.
import AppKit
@testable import AkittyKit

@MainActor enum WorkspaceRecovery {
    private struct Group: Decodable {
        let name, identity: String
        let layout: WorkspaceLayout
        let moved: WorkspaceLayout?
        let pids: [Int]
    }

    static func run(_ app: AkittyApplication, root: URL, round: Int, finish: Bool,
                    hold: Int = 0, tracker: WorkspaceRemount? = nil) async throws {
        let data = try Data(contentsOf: root.appendingPathComponent("expected.json"))
        let groups = try JSONDecoder().decode([Group].self, from: data)
        for group in groups { try group.layout.validate(); try group.moved?.validate() }
        let moved = groups.compactMap(\.moved)
        let moving = !moved.isEmpty
        let paired: [[UInt32]] = [[1, 2], [3, 4]], joined: [[UInt32]] = [[1], [3, 4, 2]]
        let odd = !round.isMultiple(of: 2)
        let uniform = groups.allSatisfy {
            $0.pids.count == 4 && !$0.layout.hasStacks && $0.layout.tabs.map(\.panes) == (moving && !odd ? joined : paired)
        }
        let stacked = tracker != nil && groups.allSatisfy { $0.pids.count == 4 && $0.layout.hasStacks }
        let starters = groups.count.isMultiple(of: 2) && groups.enumerated().allSatisfy { index, group in
            let starter: WorkspaceStarter = index.isMultiple(of: 2) ? .three : .five
            return group.pids.count == starter.count && starter.accepts(group.layout)
        }
        guard (1...8).contains(groups.count), uniform || starters || stacked,
              !moving || (tracker != nil && uniform && moved.count == groups.count
                 && moved.allSatisfy { $0.tabs.map(\.panes) == (odd ? joined : paired) && $0.selected == 2 }),
              Set(groups.flatMap(\.pids)).count == 4 * groups.count else {
            throw AkittyError.core("Expected four shells per group or pairs of three and five distinct shells.")
        }
        var windows: [TerminalWindow] = []
        var panes: [(view: TerminalView, pid: Int)] = []
        var layouts = groups.map(\.layout)
        defer { windows.forEach { $0.window?.close() } }
        func checkGeometry(_ window: TerminalWindow, _ layout: WorkspaceLayout, record: Bool = false) throws {
            window.window?.layoutIfNeeded()
            guard let original = window.tabs.selectedTabViewItem, window.workspaceLayout() == layout,
                  window.active?.session.workspacePane?.id == layout.selected,
                  window.window?.firstResponder === window.active else {
                throw AkittyError.core("The mounted tabs, pane order or focus changed.")
            }
            // A hidden tab can report its saved weights while its actual
            // bounds are zero. Select every tab and check the mounted views.
            var frames: [WorkspaceRemount.TabFrames] = []
            for (index, tab) in layout.tabs.enumerated() {
                window.selectTab(at: index)
                window.window?.layoutIfNeeded()
                guard let split = window.tabs.selectedTabViewItem?.view as? NSSplitView else {
                    throw AkittyError.core("Missing or unmeasurable test tab \(index).")
                }
                guard let focus = window.active?.session.workspacePane?.id, focus == tab.focused,
                      window.window?.firstResponder === window.active else {
                    throw AkittyError.core("Tab \(index) expected focus on \(tab.focused), got \(window.active?.session.workspacePane?.id ?? 0).")
                }
                frames.append(try measure(split, tab: tab, focused: focus, selected: original === window.tabs.selectedTabViewItem))
            }
            if record { tracker?.didCheckColumns(frames) }
            guard let selected = layout.tabs.firstIndex(where: { $0.focused == layout.selected }) else {
                throw AkittyError.core("Missing selected pane.")
            }
            window.selectTab(at: selected)
            guard window.tabs.selectedTabViewItem === original, window.workspaceLayout() == layout,
                  window.window?.firstResponder === window.active, window.active?.session.workspacePane?.id == layout.selected else {
                throw AkittyError.core("Selecting the restored tabs changed the saved layout.")
            }
        }
        for group in groups {
            let opening = try await app.workspaceClient.open(.init(host: nil, name: group.name), create: false,
                directory: nil, instance: nil, workspaceID: group.identity, allowRequests: false, preferences: .load())
            guard opening.layout == group.layout else {
                opening.discard()
                throw AkittyError.core("The reattached layout changed during host interruption \(round).")
            }
            // Assemble the native views without putting these repeated test
            // windows in front of the user's work.
            let window = try app.mountWorkspace(opening)
            windows.append(window)
            try checkGeometry(window, group.layout)
            for (pane, pid) in zip(window.panes, group.pids) {
                let view = pane.terminal
                guard view.session.workspacePane?.attachment.workspaceID == group.identity,
                      !view.session.acceptsLocalAgentRequests else {
                    throw AkittyError.core("Incorrect workspace or review state after interruption.")
                }
                panes.append((view, pid))
            }
        }
        func tick(_ view: TerminalView) -> Int? {
            let lines = view.snapshot?.lines.map { $0.trimmingCharacters(in: .whitespaces) }
            guard let line = lines?.last(where: { $0.hasPrefix("count=") }),
                  let value = Int(line.dropFirst(6)), value >= 0 else { return nil }
            return value
        }
        func check(_ phase: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(12)
            while !panes.allSatisfy({ view, pid in
                view.hasWorkspaceUpdateSource && (tracker == nil || phase != "live"
                    || (view.workspaceCounters.notifications > 0 && tick(view) != nil))
                    && view.snapshot?.lines.contains(where: {
                    $0.trimmingCharacters(in: .whitespaces) == "\(phase)=\(round)-\(pid)!"
                }) == true
            }) {
                guard clock.now < deadline, panes.allSatisfy({ !$0.view.session.workspaceDisconnected }) else {
                    throw AkittyError.core("Missing \(phase) output on a restored pane in host \(round).")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard windows.allSatisfy({ $0.window?.isVisible == false }), !app.agentRequests.enabled,
                  panes.allSatisfy({ !$0.view.session.workspaceDisconnected && $0.view.workspaceDisplayState == .notifications }) else {
                throw AkittyError.core("Unexpected window, review service or snapshot state during recovery.")
            }
            for (window, layout) in zip(windows, layouts) {
                guard window.tabChips.map(\.workspacePaneNumber) == layout.tabs.map(\.focused),
                      window.tabChips.allSatisfy({ $0.workspaceSummary == nil && $0.activity == .none }),
                      window.workspaceBar?.pending.isHidden == true,
                      window.workspaceBar?.status.stringValue == WorkspaceDisplayState.notifications.label else {
                    throw AkittyError.core("A restored tab lost its pane number or shows an unexpected alert in host \(round).")
                }
            }
        }
        try await check("detached")
        let revisions = panes.map { $0.view.snapshot?.revision }
        try Data().write(to: root.appendingPathComponent("live-\(round)"), options: .withoutOverwriting)
        try await check("live")
        let initialIDs = panes.map { app.workspaceIntentID(for: $0.view) }
        guard app.windows.count == groups.count, app.workspaceEntities().map(\.id) == initialIDs else {
            throw AkittyError.core("The mounted panes do not match the application registry.")
        }
        try tracker?.start()
        if moving, let tracker {
            let originalPanes = panes.map { $0.view.session.workspacePane?.id }
            let steps: [WorkspacePaneMove] = odd ? [.newTab, .right] : [.left]
            for (window, expected) in zip(windows, moved) {
                let subject = window.active
                let original = window.panes.map(\.terminal)
                guard subject?.session.workspacePane?.id == 2 else { throw AkittyError.core("Wrong pane before move.") }
                for step in steps {
                    guard window.moveWorkspacePane(step), window.active === subject,
                          window.window?.firstResponder === subject, window.window?.isVisible == false,
                          window.panes.count == original.count,
                          window.panes.allSatisfy({ pane in original.contains { $0 === pane.terminal } }) else {
                        throw AkittyError.core("A pane move lost its original view, focus or tab in round \(round).")
                    }
                    if step == .newTab {
                        let intermediate = WorkspaceLayout(selected: 2, tabs: [
                            .init(panes: [1], focused: 1, weights: [1]),
                            .init(panes: [2], focused: 2, weights: [1]),
                            .init(panes: [3, 4], focused: 4, weights: [620000, 380000])
                        ])
                        try checkGeometry(window, intermediate)
                    }
                    tracker.didMovePane()
                }
                try checkGeometry(window, expected)
            }
            layouts = moved
            let ordered = windows.flatMap(\.panes).map { app.workspaceIntentID(for: $0.terminal) }
            guard app.workspaceEntities().map(\.id) == ordered,
                  panes.map({ app.workspaceIntentID(for: $0.view) }) == initialIDs,
                  panes.map({ $0.view.session.workspacePane?.id }) == originalPanes,
                  panes.allSatisfy({ !$0.view.session.acceptsLocalAgentRequests }) else {
                throw AkittyError.core("Moving panes changed the attachment references.")
            }
            try await check("live")
        }
        if hold > 0 {
            var remaining = hold
            while remaining > 0 {
                // Avoid leaving a one-second interval for a hidden pane.
                let interval = remaining > 6 ? 5 : remaining
                let live = panes.map { tick($0.view) }
                try await Task.sleep(for: .seconds(interval))
                try await check("live")
                for (pane, previous) in zip(panes, live) {
                    guard let previous, let current = tick(pane.view), current > previous else {
                        throw AkittyError.core("A reattached pane stopped receiving updates.")
                    }
                }
                remaining -= interval
            }
        }
        // Even zero-hold move and stack tests require fresh PID-tagged output on
        // every original view after it reaches its final position.
        if hold > 0 || moving || stacked {
            try Data().write(to: root.appendingPathComponent("confirm-\(round)"), options: .withoutOverwriting)
            try await check("confirmed")
        }
        for (window, layout) in zip(windows, layouts) {
            let actual = window.workspaceLayout()
            guard actual == layout else {
                throw AkittyError.core("Layout changed under live output in round \(round). Expected \(layout), got \(String(describing: actual)).")
            }
            guard window.window?.firstResponder === window.active,
                  window.active?.session.workspacePane?.id == layout.selected else {
                throw AkittyError.core("Lost keyboard focus on pane \(layout.selected) in round \(round).")
            }
            // Save the final frames. A correct first layout may change when
            // the next asynchronous snapshot or resize reaches a hidden tab.
            if stacked { try checkGeometry(window, layout, record: true) }
        }
        guard zip(panes, revisions).allSatisfy({ pane, previous in
            guard let previous, let current = pane.view.snapshot?.revision else { return false }
            return current > previous
        }) else { throw AkittyError.core("Live output did not advance every restored screen.") }
        try IntentHostChecks.checkPreferences()
        try tracker?.observe(windows)
        if !finish {
            try Data().write(to: root.appendingPathComponent("observed-\(round)"), options: .withoutOverwriting)
            try await Task.sleep(for: .seconds(20))
            throw AkittyError.core("The driver did not interrupt the private test host.")
        }
    }

    // Measure AppKit directly. Reading the controller's saved shares alone
    // would miss a collapsed column or an inverted row order on screen.
    private static func measure(_ split: NSSplitView, tab: WorkspaceLayout.Tab,
                                focused: UInt32, selected: Bool) throws -> WorkspaceRemount.TabFrames {
        let root = split.convert(split.bounds, to: nil)
        let columns = split.arrangedSubviews
        let widths = tab.weights, heights = tab.rowWeights ?? Array(repeating: [1], count: widths.count)
        let available = root.width - split.dividerThickness * CGFloat(widths.count - 1)
        guard split.window != nil, !split.isHiddenOrHasHiddenAncestor, split.isVertical,
              columns.count == widths.count, available > 0, root.width >= 100, root.height >= 100 else {
            throw AkittyError.core("Missing or unmeasurable mounted columns.")
        }
        var dividers = [split.dividerThickness], frames: [[CGFloat]] = []
        var nextX = root.minX
        for (index, column) in columns.enumerated() {
            let box = column.convert(column.bounds, to: nil)
            let width = available * CGFloat(widths[index]) / CGFloat(widths.reduce(0, +))
            guard !column.isHidden, !split.isSubviewCollapsed(column),
                  abs(box.minY - root.minY) < 0.01, abs(box.height - root.height) < 0.01,
                  box.width > 0, abs(box.width - width) <= 1, abs(box.minX - nextX) < 0.01 else {
                throw AkittyError.core("Column \(index + 1) has the wrong position or width.")
            }
            nextX = box.maxX + split.dividerThickness
            let shares = heights[index]
            let views: [NSView], divider: CGFloat
            if shares.count == 1 {
                views = [column]; divider = 0
            } else {
                guard let stack = column as? NSSplitView, !stack.isVertical, stack.arrangedSubviews.count == shares.count else {
                    throw AkittyError.core("Missing row stack in column \(index + 1).")
                }
                views = stack.arrangedSubviews; divider = stack.dividerThickness
            }
            dividers.append(divider)
            let height = root.height - divider * CGFloat(views.count - 1)
            var nextY = root.maxY
            for (view, share) in zip(views, shares) {
                let rect = view.convert(view.bounds, to: nil)
                let expected = height * CGFloat(share) / CGFloat(shares.reduce(0, +))
                guard let pane = view as? TerminalPane, let id = pane.terminal.session.workspacePane?.id,
                      !pane.terminal.isHiddenOrHasHiddenAncestor, pane.terminal.window === split.window,
                      pane.terminal.frame.equalTo(pane.bounds),
                      (view.superview as? NSSplitView)?.isSubviewCollapsed(view) == false,
                      frames.count < tab.panes.count, id == tab.panes[frames.count],
                      abs(rect.minX - box.minX) < 0.01, abs(rect.width - box.width) < 0.01,
                      rect.height > 0, abs(rect.maxY - nextY) < 0.01, abs(rect.height - expected) <= 1 else {
                    throw AkittyError.core("Unexpected pane at slot \(frames.count) of \(tab.panes), column \(index + 1). Expected top \(nextY) and height \(expected) in \(box), measured \(rect).")
                }
                frames.append([CGFloat(id), rect.minX - root.minX, root.maxY - rect.maxY, rect.width, rect.height])
                nextY = rect.minY - divider
            }
            guard abs(nextY + divider - root.minY) < 0.01 else { throw AkittyError.core("Rows do not fill the column.") }
        }
        guard abs(nextX - split.dividerThickness - root.maxX) < 0.01, frames.count == tab.panes.count else {
            throw AkittyError.core("Panes do not fill their tab.")
        }
        return .init(focused: focused, selected: selected, size: [root.width, root.height],
                     dividers: dividers, panes: frames)
    }
}
