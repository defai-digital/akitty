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

    static func run(_ app: AkittyApplication, root: URL, round: Int, finish: Bool) async throws {
        let data = try Data(contentsOf: root.appendingPathComponent("expected.json"))
        let groups = try JSONDecoder().decode([Group].self, from: data)
        guard (1...8).contains(groups.count), groups.allSatisfy({
            $0.pids.count == 4 && $0.layout.tabs.map(\.panes) == [[1, 2], [3, 4]]
        }), Set(groups.flatMap(\.pids)).count == 4 * groups.count else {
            throw AkittyError.core("Expected two tabs and four distinct shells in each test workspace.")
        }
        var windows: [TerminalWindow] = []
        var panes: [(view: TerminalView, pid: Int)] = []
        defer { windows.forEach { $0.window?.close() } }
        for group in groups {
            let opening = try await app.workspaceClient.open(.init(host: nil, name: group.name), create: false,
                directory: nil, instance: nil, workspaceID: group.identity, allowRequests: false, preferences: .load())
            guard let first = opening.sessions.first, opening.layout == group.layout else {
                throw AkittyError.core("The reattached layout changed during host interruption \(round).")
            }
            // Assemble the native views without putting these repeated test
            // windows in front of the user's work.
            let window = try TerminalWindow(app: app, workspaceSession: first)
            windows.append(window)
            try window.restoreWorkspace(opening)
            window.window?.layoutIfNeeded()
            guard window.workspaceLayout() == group.layout,
                  window.active?.session.workspacePane?.id == group.layout.selected,
                  window.panes.compactMap({ $0.terminal.session.workspacePane?.id }) == group.layout.ids else {
                throw AkittyError.core("The mounted tabs, pane order or focus changed.")
            }
            // A hidden tab can report its saved weights while its actual
            // bounds are zero. Select both tabs and check the mounted views.
            for (index, tab) in group.layout.tabs.enumerated() {
                window.selectTab(at: index)
                window.window?.layoutIfNeeded()
                guard let split = window.tabs.selectedTabViewItem?.view as? NSSplitView,
                      split.arrangedSubviews.count == 2, split.bounds.width > split.dividerThickness else {
                    throw AkittyError.core("Missing or unmeasurable test tab \(index).")
                }
                guard window.active?.session.workspacePane?.id == tab.focused else {
                    throw AkittyError.core("Tab \(index) expected focus on \(tab.focused), got \(window.active?.session.workspacePane?.id ?? 0).")
                }
                let available = split.bounds.width - split.dividerThickness
                for (view, weight) in zip(split.arrangedSubviews, tab.weights) {
                    guard abs(view.frame.width - available * CGFloat(weight) / 1_000_000) <= 1 else {
                        throw AkittyError.core("A restored divider is more than one point out of position.")
                    }
                }
            }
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
        func check(_ phase: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(12)
            while !panes.allSatisfy({ view, pid in
                view.hasWorkspaceUpdateSource && view.snapshot?.lines.contains(where: {
                    $0.trimmingCharacters(in: .whitespaces) == "\(phase)=\(round)-\(pid)!"
                }) == true
            }) {
                guard clock.now < deadline, panes.allSatisfy({ !$0.view.session.workspaceDisconnected }) else {
                    throw AkittyError.core("Missing \(phase) output on a restored pane in host \(round).")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard windows.allSatisfy({ $0.window?.isVisible == false }), !app.agentRequests.enabled,
                  panes.allSatisfy({ $0.view.workspaceDisplayState == .notifications }) else {
                throw AkittyError.core("Unexpected window, review service or snapshot state during recovery.")
            }
        }
        try await check("detached")
        let revisions = panes.map { $0.view.snapshot?.revision }
        try Data().write(to: root.appendingPathComponent("live-\(round)"), options: .withoutOverwriting)
        try await check("live")
        guard zip(panes, revisions).allSatisfy({ pane, previous in
            guard let previous, let current = pane.view.snapshot?.revision else { return false }
            return current > previous
        }) else { throw AkittyError.core("Live output did not advance every restored screen.") }
        try IntentHostChecks.checkPreferences()
        if !finish {
            try Data().write(to: root.appendingPathComponent("observed-\(round)"), options: .withoutOverwriting)
            try await Task.sleep(for: .seconds(20))
            throw AkittyError.core("The driver did not interrupt the private test host.")
        }
    }
}
