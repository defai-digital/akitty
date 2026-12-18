// Only the private test host is interrupted. No installed app, shell
// integration, saved preferences or local review service participates.
import AppKit
@testable import AkittyKit

@MainActor enum WorkspaceRecovery {
    private struct Group: Decodable {
        let name, identity: String
        let layout: WorkspaceLayout
        let pids: [Int]
    }

    static func run(_ app: AkittyApplication, root: URL, round: Int, finish: Bool,
                    hold: Int = 0, tracker: WorkspaceRemount? = nil) async throws {
        let data = try Data(contentsOf: root.appendingPathComponent("expected.json"))
        let groups = try JSONDecoder().decode([Group].self, from: data)
        for group in groups { try group.layout.validate() }
        let uniform = groups.allSatisfy {
            $0.pids.count == 4 && $0.layout.tabs.map(\.panes) == [[1, 2], [3, 4]]
        }
        let starters = groups.count.isMultiple(of: 2) && groups.enumerated().allSatisfy { index, group in
            let starter: WorkspaceStarter = index.isMultiple(of: 2) ? .three : .five
            return group.pids.count == starter.count && starter.accepts(group.layout)
        }
        guard (1...8).contains(groups.count), uniform || starters,
              Set(groups.flatMap(\.pids)).count == 4 * groups.count else {
            throw AkittyError.core("Expected four shells per group or pairs of three and five distinct shells.")
        }
        var windows: [TerminalWindow] = []
        var panes: [(view: TerminalView, pid: Int)] = []
        defer { windows.forEach { $0.window?.close() } }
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
            window.window?.layoutIfNeeded()
            guard window.workspaceLayout() == group.layout,
                  window.active?.session.workspacePane?.id == group.layout.selected,
                  window.window?.firstResponder === window.active,
                  window.panes.compactMap({ $0.terminal.session.workspacePane?.id }) == group.layout.ids else {
                throw AkittyError.core("The mounted tabs, pane order or focus changed.")
            }
            // A hidden tab can report its saved weights while its actual
            // bounds are zero. Select every tab and check the mounted views.
            for (index, tab) in group.layout.tabs.enumerated() {
                window.selectTab(at: index)
                window.window?.layoutIfNeeded()
                guard let split = window.tabs.selectedTabViewItem?.view as? NSSplitView,
                      split.arrangedSubviews.count == tab.panes.count, split.bounds.width > split.dividerThickness else {
                    throw AkittyError.core("Missing or unmeasurable test tab \(index).")
                }
                guard window.active?.session.workspacePane?.id == tab.focused,
                      window.window?.firstResponder === window.active else {
                    throw AkittyError.core("Tab \(index) expected focus on \(tab.focused), got \(window.active?.session.workspacePane?.id ?? 0).")
                }
                let available = split.bounds.width - split.dividerThickness * CGFloat(tab.panes.count - 1)
                let total = CGFloat(tab.weights.reduce(0, +))
                for (view, weight) in zip(split.arrangedSubviews, tab.weights) {
                    guard abs(view.frame.width - available * CGFloat(weight) / total) <= 1 else {
                        throw AkittyError.core("A restored divider is more than one point out of position.")
                    }
                }
            }
            guard let selected = group.layout.tabs.firstIndex(where: { $0.focused == group.layout.selected }) else {
                throw AkittyError.core("Missing selected pane.")
            }
            window.selectTab(at: selected)
            guard window.workspaceLayout() == group.layout else {
                throw AkittyError.core("Selecting the restored tabs changed the saved layout.")
            }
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
            for (window, group) in zip(windows, groups) {
                guard window.tabChips.map(\.workspacePaneNumber) == group.layout.tabs.map(\.focused),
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
        guard app.windows.count == groups.count,
              app.workspaceEntities().map(\.id) == panes.map({ app.workspaceIntentID(for: $0.view) }) else {
            throw AkittyError.core("The mounted panes do not match the application registry.")
        }
        try tracker?.start()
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
            try Data().write(to: root.appendingPathComponent("confirm-\(round)"), options: .withoutOverwriting)
            try await check("confirmed")
        }
        for (window, group) in zip(windows, groups) {
            guard window.workspaceLayout() == group.layout, window.window?.firstResponder === window.active,
                  window.active?.session.workspacePane?.id == group.layout.selected else {
                throw AkittyError.core("Layout or keyboard focus changed under live output.")
            }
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
}
