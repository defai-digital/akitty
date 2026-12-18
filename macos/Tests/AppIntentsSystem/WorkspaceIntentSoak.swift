// Opt-in, in-process check on a hidden Mac window. Only the harness sends
// prompts. The App Intents read current pane references and observed state.
import AppIntents
import AppKit
@testable import AkittyKit

@MainActor enum WorkspaceIntentSoak {
    static func run(_ app: AkittyApplication, root: URL, seconds: Int) async throws {
        let agents = try JSONDecoder().decode([Int].self, from: Data(contentsOf: root.appendingPathComponent("agents")))
        guard agents.count == 4, Set(agents).count == 4, agents.allSatisfy({ $0 > 1 }) else {
            throw AkittyError.core("Expected four independent local agents.")
        }
        let listed = try await app.workspaceClient.list(host: nil).first { $0.name == "intent-soak" }
        let opening = try await app.workspaceClient.open(WorkspaceTarget(host: nil, name: "intent-soak"),
            create: false, directory: nil, instance: nil, workspaceID: listed?.workspace_id,
            allowRequests: false, preferences: TerminalPreferences())
        let window = try app.showWorkspaceTerminal(opening)
        defer { window.window?.close() }
        window.window?.orderOut(nil)
        let views = window.panes.map(\.terminal)
        guard views.count == agents.count, window.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3, 4]],
              let focus = window.active else {
            throw AkittyError.core("The agent workspace did not restore both splits and tabs.")
        }
        func check(_ label: String, timeout: Int = 8, _ ready: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(timeout)
            while !ready() {
                guard clock.now < deadline, views.allSatisfy({ $0.snapshot?.exited != true }) else {
                    throw AkittyError.core("Missing \(label) in the live agent workspace.")
                }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        func contains(_ view: TerminalView, _ expected: String) -> Bool {
            view.snapshot?.lines.contains { $0.trimmingCharacters(in: .whitespaces) == expected } == true
        }
        try await check("initial agent identities") {
            views.enumerated().allSatisfy { i, view in
                view.hasWorkspaceUpdateSource && contains(view, "ready=\(agents[i])")
            }
        }
        let query = WorkspacePaneEntityQuery()
        let initial = try await query.allEntities()
        let ids = initial.map(\.id)
        guard Set(ids).count == 4, initial.map(\.name) == (1...4).map({ "intent-soak · Pane \($0)" }) else {
            throw AkittyError.core("Unexpected initial workspace references.")
        }
        let rounds = seconds / 10 + 1
        let clock = ContinuousClock()
        let start = clock.now
        for index in 0..<rounds {
            try await clock.sleep(until: start + .seconds(index * 10))
            let markers = (1...4).map { "soak-0-\($0)-" + String(format: "%06d", index + 1) }
            for (view, marker) in zip(views, markers) { view.send(marker + "\r") }
            let listed = try await ListWorkspacePanesIntent().perform().value
            let ordinary = try await ListTerminalsIntent().perform().value
            let resolved = try await query.entities(for: ids.reversed())
            guard listed?.map(\.id) == ids, ordinary?.isEmpty == true, resolved.map(\.id) == ids.reversed() else {
                throw AkittyError.core("A pane changed identity or appeared in the wrong list.")
            }
            for (i, pane) in initial.enumerated() {
                let status = GetWorkspacePaneStatusIntent()
                status.pane = pane
                guard let current = try await status.perform().value, current.id == pane.id,
                      current.name == pane.name, current.connection == "This Mac", current.state == "Attached",
                      try app.resolveWorkspaceIntent(pane.id).1 === views[i] else {
                    throw AkittyError.core("Unexpected App Intents status in round \(index + 1).")
                }
            }
            // No manual poll or follow-up input. The 15-second data backstop
            // cannot by itself keep a 10-second cadence across this run.
            try await check("round \(index + 1) replies") {
                views.enumerated().allSatisfy { i, view in
                    contains(view, "pid=\(agents[i])") && contains(view, "output=\(markers[i])")
                }
            }
            guard views.allSatisfy(\.hasWorkspaceUpdateSource), window.active === focus,
                  window.window?.isVisible == false, !app.agentRequests.enabled else {
                throw AkittyError.core("The workspace changed update source, focus, visibility or review settings.")
            }
            if index.isMultiple(of: 30) || index + 1 == rounds {
                try Data(String(index + 1).utf8).write(to: root.appendingPathComponent("round"), options: .atomic)
            }
        }
        try await check("last resource sample", timeout: 20) {
            FileManager.default.fileExists(atPath: root.appendingPathComponent("sampled").path)
        }
        // Sampling the current mode once per round can miss a transient
        // fallback or queue rejection. Capture cumulative counts before exit.
        try JSONEncoder().encode(views.map(\.workspaceCounters))
            .write(to: root.appendingPathComponent("updates"), options: .withoutOverwriting)
        // The adapter keeps the PTY alive for 155 seconds after its CLI exits
        // so the other three processes can finish before we close the window.
        for view in views { view.send("end\r") }
        try await check("orderly agent shutdown", timeout: 150) {
            views.enumerated().allSatisfy { i, view in contains(view, "stopped=\(agents[i])") }
        }
        let totals = ["rounds": rounds, "status_calls": rounds * views.count, "list_calls": 2 * rounds,
                      "ordered_queries": rounds, "verified_outputs": rounds * views.count,
                      "verified_agent_exits": agents.count]
        try JSONEncoder().encode(totals).write(to: root.appendingPathComponent("checks"), options: .withoutOverwriting)
    }
}
