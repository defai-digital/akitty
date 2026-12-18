#if DEBUG && AKITTY_SSH_FIXTURE
import AppKit
import Darwin
import XCTest
@testable import AgentIPC
@testable import AkittyKit

extension WorkspaceTests {
    /// One offscreen AppKit process, one Linux workspace, and a new SSH
    /// transport per attach. Only the offline Docker runner builds this test.
    @MainActor func testRepeatedSSHLossRetainsOriginalShells() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let config = environment["AKITTY_TEST_SSH_CONFIG"],
              config.range(of: #"^/private/tmp/ak-ssh\.[a-zA-Z0-9]{8}/config$"#, options: .regularExpression) != nil,
              let rounds = Int(environment["AKITTY_TEST_SSH_ROUNDS"] ?? ""), (1...250).contains(rounds),
              let hold = Int(environment["AKITTY_TEST_SSH_HOLD"] ?? ""), (6...600).contains(hold) else {
            return XCTFail("Run scripts/test-workspace-ssh-mac.sh --reconnects COUNT HOLD_SECONDS.")
        }
        let root = URL(fileURLWithPath: config).deletingLastPathComponent()
        _ = NSApplication.shared
        let client = WorkspaceClient(environment: environment)
        let app = AkittyApplication(workspaceClient: client, eventStore: AgentEventStore(directory: root.appendingPathComponent("events")))
        let previous = NSApp.delegate
        NSApp.delegate = app
        defer {
            app.agentRequests.stop()
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
        }
        let target = WorkspaceTarget(host: "akittycheck@127.0.0.1", name: "relay-soak")
        func mount(_ id: String?) async throws -> TerminalWindow {
            let opening = try await client.open(target, create: id == nil, directory: nil, instance: nil,
                                                workspaceID: id, allowRequests: false, preferences: .init())
            let controller = try app.mountWorkspace(opening)
            try await waitForLayout(controller, count: id == nil ? 1 : 4)
            return controller
        }
        var owner = try await mount(nil)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        owner.perform(.newTab)
        try await waitForLayout(owner, count: 3)
        owner.perform(.split)
        try await waitForLayout(owner, count: 4)
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        let layout = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(layout.tabs.map(\.panes), [[1, 2], [3, 4]])
        XCTAssertEqual(layout.selected, 4)

        func checkLayout() async throws {
            try await waitForRelay("four live notifications") {
                owner.panes.count == 4 && owner.panes.allSatisfy {
                    $0.terminal.hasWorkspaceUpdateSource && $0.terminal.workspaceDisplayState == .notifications
                }
            }
            XCTAssertEqual(owner.workspaceLayout(), layout)
            XCTAssertEqual(owner.active?.session.workspacePane?.id, 4)
            XCTAssertTrue(owner.panes.allSatisfy {
                let view = $0.terminal
                return view.session.workspacePane?.attachment.workspaceID == identity && !view.session.acceptsLocalAgentRequests &&
                    view.sshReview == nil
            })
            XCTAssertTrue(app.windows.count == 1 && app.windows.first === owner)
            XCTAssertTrue(owner.window?.isVisible == false)
            XCTAssertNil(owner.window?.attachedSheet)
        }
        func checkListing(attached: Bool) async throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 15
            repeat {
                let entries = try await client.list(host: target.host)
                guard entries.count == 1, let row = entries.first, row.workspace_id == identity,
                      row.name == target.name, row.pane_count == 4, !row.exited, row.unavailable != true else {
                    throw AkittyError.core("Expected the same live Linux workspace and its four panes.")
                }
                if row.attached == attached { return }
                try await Task.sleep(for: .milliseconds(100))
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw AkittyError.core("The Linux workspace did not report the expected attachment state.")
        }

        // Re-read the Linux shell's start time on each observation. Keep the
        // shell-local token, start time and PID out of the report.
        var tokens: [UInt32: String] = [:], pids: [UInt32: Int] = [:], starts: [UInt32: UInt64] = [:]
        func write(_ phase: String, duringLoss round: Int? = nil) throws {
            for view in owner.panes.map(\.terminal) {
                let id = try XCTUnwrap(view.session.workspacePane?.id)
                func marker(_ name: String) -> String {
                    "printf '\\n\(name)-\(id)-%s-%d-%s!\\n' \"$soak\" \"$$\" \"$(awk '{print $22}' /proc/$$/stat)\""
                }
                var command = marker(phase)
                if let round {
                    command += "; until test -f /tmp/go-\(round); do sleep 0.1; done; "
                    command += marker("gap\(round)") + " && : > /tmp/written-\(round)-\(id)"
                }
                if phase == "start" {
                    let token = UUID().uuidString.prefix(8)
                    tokens[id] = String(token)
                    command = "soak=\(token); " + command
                }
                view.send(command + "\r")
            }
        }
        func verify(_ phase: String) async throws {
            for view in owner.panes.map(\.terminal) {
                let id = try XCTUnwrap(view.session.workspacePane?.id), token = try XCTUnwrap(tokens[id])
                let prefix = "\(phase)-\(id)-\(token)-"
                var found: [(Int, UInt64)] = []
                try await waitForRelay("\(phase) in pane \(id)") {
                    found = view.snapshot?.lines.compactMap {
                        let line = $0.trimmingCharacters(in: .whitespaces)
                        guard line.hasPrefix(prefix), line.last == "!" else { return nil }
                        let fields = line.dropFirst(prefix.count).dropLast().split(separator: "-", omittingEmptySubsequences: false)
                        guard fields.count == 2, let pid = Int(fields[0]), let start = UInt64(fields[1]) else { return nil }
                        return (pid, start)
                    } ?? []
                    return !found.isEmpty
                }
                let (pid, start) = found[0]
                if phase == "start" { pids[id] = pid; starts[id] = start }
                guard found.count == 1, pid > 0, start > 0, pids[id] == pid, starts[id] == start else {
                    throw AkittyError.core("A remote shell changed or duplicated output in pane \(id).")
                }
            }
        }
        try await checkLayout()
        try await checkListing(attached: true)
        try write("start")
        try await verify("start")
        XCTAssertEqual(Set(pids.values).count, 4)
        let start = ProcessInfo.processInfo.systemUptime
        var samples: [[String: Any]] = []
        for round in 1...rounds {
            let live = ProcessInfo.processInfo.systemUptime
            try await Task.sleep(for: .seconds(hold / 2))
            let connected = ProcessInfo.processInfo.systemUptime - live
            if round > 1 { try await verify("after\(round - 1)") }
            let gap = "gap\(round)"
            try write("before\(round)", duringLoss: round)
            try await verify("before\(round)")
            let views = owner.panes.map(\.terminal)
            XCTAssertTrue(views.allSatisfy { !$0.workspaceDisconnectReported })
            // Advance only the disposable SSH proxy generation. AkiTTY must
            // detect the lost transport without an application detach call.
            try Data(String(round).utf8).write(to: root.appendingPathComponent("epoch"), options: .atomic)
            try await waitForRelay("reported writer loss") { views.allSatisfy { $0.workspaceDisconnectReported } }
            try await checkListing(attached: false)
            let frozen = views.map { $0.snapshot?.lines }
            let lost = ProcessInfo.processInfo.systemUptime
            try Data().write(to: root.appendingPathComponent("detached-\(round)"), options: .withoutOverwriting)
            try await waitForRelay("four writes during disconnection", timeout: 20) {
                FileManager.default.fileExists(atPath: root.appendingPathComponent("written-\(round)").path)
            }
            try await Task.sleep(for: .seconds(hold - hold / 2))
            let detached = ProcessInfo.processInfo.systemUptime - lost
            XCTAssertEqual(views.map { $0.snapshot?.lines }, frozen)
            XCTAssertTrue(views.allSatisfy {
                $0.workspaceDisplayState == .disconnected && $0.sshReview == nil &&
                    !$0.session.acceptsLocalAgentRequests && $0.snapshot?.lines.contains { $0.hasPrefix(gap + "-") } == false
            })
            try await checkListing(attached: false)
            owner.window?.close()
            try await waitForRelay("retired window") { app.windows.isEmpty }
            let attach = ProcessInfo.processInfo.systemUptime
            owner = try await mount(identity)
            try await checkLayout()
            try await verify(gap)
            let latency = (ProcessInfo.processInfo.systemUptime - attach) * 1_000
            try write("after\(round)")
            try await verify("after\(round)")
            try await checkListing(attached: true)
            try await verify(gap)
            try await verify("after\(round)")
            let counts = try relayHostCounts()
            samples.append(["round": round, "connected_seconds": connected, "detached_seconds": detached,
                            "reconnect_ms": latency, "elapsed_seconds": ProcessInfo.processInfo.systemUptime - start,
                            "host_rss_kib": counts.rss, "descriptors": counts.descriptors])
            let point = try JSONSerialization.data(withJSONObject: samples[round - 1], options: .sortedKeys)
            FileHandle.standardError.write(Data("Verified SSH reconnect \(round)/\(rounds) ".utf8) + point + Data([10]))
        }
        let session = try XCTUnwrap(owner.active?.session)
        let warning = try await LocalSocket.blocking { try session.endWorkspace() }
        XCTAssertNil(warning)
        let remaining = try await client.list(host: target.host)
        XCTAssertTrue(remaining.isEmpty)
        guard testRun?.failureCount == 0 else { return }
        let record: [String: Any] = ["schema": 1, "result": "pass", "ssh_reconnects": rounds, "hold_seconds": hold,
                                     "panes": owner.panes.count, "tabs": layout.tabs.count, "unique_shells": Set(pids.values).count,
                                     "elapsed_seconds": ProcessInfo.processInfo.systemUptime - start, "samples": samples]
        try JSONSerialization.data(withJSONObject: record, options: .sortedKeys)
            .write(to: root.appendingPathComponent("reconnects.json"), options: .withoutOverwriting)
    }

    @MainActor private func waitForRelay(_ description: String, timeout: Double = 15, _ ready: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !ready() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw AkittyError.core("Timed out waiting for " + description)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func relayHostCounts() throws -> (rss: UInt64, descriptors: Int) {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1_024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let used = fds.withUnsafeMutableBytes {
            proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard Int(used) < fds.count * stride else {
            throw AkittyError.core("SSH host reached the \(fds.count)-descriptor measurement limit.")
        }
        guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size, info.pti_resident_size > 0,
              used > 0, Int(used) % stride == 0 else {
            throw AkittyError.core("SSH host accounting unavailable.")
        }
        return (info.pti_resident_size / 1_024, Int(used) / stride)
    }
}
#endif
