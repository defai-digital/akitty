#if DEBUG && AKITTY_PROJECT_FIXTURE
import AppKit
import Darwin
import XCTest
@testable import AkittyKit

/// Written in the private test root, outside the project the shells use.
/// PIDs are observations for comparison only. Never send a signal to one.
private struct ProjectCheckpoint: Codable {
    struct Shell: Codable, Equatable {
        let pid: pid_t
        let started: UInt64

        init(pid: pid_t, daemon: pid_t) throws {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, daemon > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_pid == UInt32(pid), info.pbi_ppid == UInt32(daemon), info.pbi_start_tvsec > 0 else {
                throw AkittyError.core("Expected a live shell owned by the private workspace daemon")
            }
            self.pid = pid
            started = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        }
    }

    let identity: String
    let writer: pid_t
    let shells: [UInt32: Shell]

    func verify(daemon: pid_t) throws {
        guard WorkspaceTarget.validID(identity), shells.keys.sorted() == [1, 2, 3, 4, 5],
              Set(shells.values.map(\.pid)).count == 5 else { throw AkittyError.core("Invalid project checkpoint") }
        for shell in shells.values {
            guard try Shell(pid: shell.pid, daemon: daemon) == shell else {
                throw AkittyError.core("A project shell was replaced")
            }
        }
    }

    func beforeInterruption(in project: URL) async throws -> Never {
        let root = project.deletingLastPathComponent()
        let data = try JSONEncoder().encode(self)
        guard data.count <= 1024 else { throw AkittyError.core("Oversized project checkpoint") }
        try data.write(to: root.appendingPathComponent("live.json"), options: .atomic)
        let environment = ProcessInfo.processInfo.environment
        for _ in 0..<600 {
            guard writer == getpid(), environment["AKITTY_TEST_PROJECT_MODE"] == "writer",
                  environment["AKITTY_TEST_PROJECT_PARENT"] == String(getppid()),
                  URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "xctest" else { break }
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("interrupt").path) {
                // Only this extra test process can interrupt itself. No normal
                // teardown, window close, detach or writer shutdown may run.
                Darwin.kill(getpid(), SIGKILL)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AkittyError.core("The private project host was not interrupted")
    }

    static func read(_ url: URL) throws -> Self {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 1025), data.count <= 1024 else {
            throw AkittyError.core("Missing or oversized project checkpoint")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

extension WorkspaceTests {
    /// Keep the daemon in this parent. The child is the sole owner of the
    /// first window, with the second turn held open by the offline server.
    @MainActor private func interruptProjectHost(_ project: URL, client: WorkspaceClient, helper: URL,
                                                environment: [String: String], daemon: pid_t) async throws -> ProjectCheckpoint {
        let root = project.deletingLastPathComponent(), ready = root.appendingPathComponent("live.json")
        let runner = URL(fileURLWithPath: CommandLine.arguments[0])
        let bundle = Bundle(for: WorkspaceTests.self).bundleURL
        guard runner.lastPathComponent == "xctest", bundle.lastPathComponent == "AkittyKitTests.xctest",
              let directory = environment["AKITTY_WORKSPACE_DIR"], !FileManager.default.fileExists(atPath: ready.path) else {
            throw AkittyError.core("Use a fresh standalone XCTest project fixture")
        }
        let child = Process()
        child.executableURL = runner
        child.arguments = ["-XCTest", "AkittyKitTests.WorkspaceTests/testThreeClientsAndTwoShellsAcrossLocalProjectDetach", bundle.path]
        child.currentDirectoryURL = root
        child.environment = [
            "HOME": directory, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "ZDOTDIR": directory,
            "AKITTY_TEST_PROJECT": project.path, "AKITTY_TEST_PROJECT_MODE": "writer",
            "AKITTY_TEST_PROJECT_PARENT": String(getpid()), "AKITTY_TEST_PROJECT_HELPER": helper.path,
            "AKITTY_TEST_PROJECT_DAEMON": String(daemon),
            "AKITTY_WORKSPACE_DIR": directory, "LIBDISPATCH_COOPERATIVE_POOL_STRICT": "1",
        ]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.standardError
        try child.run()
        defer {
            // An early test failure must also reap the child before removing
            // its helper and working directory. SIGTERM cannot count as a pass.
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        for _ in 0..<1200 {
            if !child.isRunning || FileManager.default.fileExists(atPath: ready.path) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard child.isRunning else { throw AkittyError.core("First project host exited before interruption") }
        guard FileManager.default.fileExists(atPath: ready.path) else {
            throw AkittyError.core("Timed out waiting for the first project host's live checkpoint")
        }
        let checkpoint = try ProjectCheckpoint.read(ready)
        guard checkpoint.writer == child.processIdentifier else { throw AkittyError.core("Unexpected project writer") }
        try checkpoint.verify(daemon: daemon)
        let listed = try await client.list(host: nil)
        guard listed.count == 1, let group = listed.first, group.name == "project", group.attached,
              group.workspace_id == checkpoint.identity, group.pane_count == 5, !group.exited,
              FileManager.default.fileExists(atPath: project.appendingPathComponent("held-2").path),
              !FileManager.default.fileExists(atPath: project.appendingPathComponent("run-2").path) else {
            throw AkittyError.core("The project was not attached with the second turn held")
        }
        try Data().write(to: root.appendingPathComponent("interrupt"), options: .withoutOverwriting)
        for _ in 0..<200 where child.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        guard !child.isRunning, child.terminationReason == .uncaughtSignal, child.terminationStatus == SIGKILL else {
            throw AkittyError.core("Expected the first project host to exit by SIGKILL")
        }
        return checkpoint
    }

    /// A response can leave the offline model only after all three clients
    /// have submitted that round's prompt and the native test opens its gate.
    @MainActor func testThreeClientsAndTwoShellsAcrossLocalProjectDetach() async throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["AKITTY_TEST_PROJECT"])
        guard path.range(of: #"^/private/tmp/ak-project\.[a-zA-Z0-9]{8}/project$"#,
                         options: .regularExpression) != nil else {
            throw AkittyError.core("Use scripts/test-workspace-project.sh")
        }
        let project = URL(fileURLWithPath: path)
        let variables = ProcessInfo.processInfo.environment
        let mode = variables["AKITTY_TEST_PROJECT_MODE"] ?? "detach"
        let helper: URL, env: [String: String], daemon: pid_t
        if mode == "writer" {
            // The parent owns the private helper, including its teardown.
            guard variables["AKITTY_TEST_PROJECT_PARENT"] == String(getppid()),
                  let directory = variables["AKITTY_WORKSPACE_DIR"], directory == variables["HOME"],
                  let owner = pid_t(variables["AKITTY_TEST_PROJECT_DAEMON"] ?? ""), owner > 1,
                  directory.range(of: #"^/(private/)?tmp/ak-swift-[A-Fa-f0-9-]{36}$"#, options: .regularExpression) != nil,
                  let binary = variables["AKITTY_TEST_PROJECT_HELPER"],
                  URL(fileURLWithPath: binary).lastPathComponent == "akitty-workspace" else {
                throw AkittyError.core("Expected a child of the private project fixture")
            }
            _ = NSApplication.shared
            helper = URL(fileURLWithPath: binary)
            daemon = owner
            env = variables
        } else {
            guard ["detach", "interrupt"].contains(mode) else { throw AkittyError.core("Unexpected project mode") }
            let server = Process()
            (helper, env) = try await privateWorkspaceHelper(daemon: server)
            daemon = server.processIdentifier
        }
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "project")
        let roles = ["ax-code", "claude", "codex", "tests", "gate"]
        let labelDirectory = project.deletingLastPathComponent().appendingPathComponent("private-labels")
        let saved = "Project tests", temporary = "Temporary editor"
        func detached(_ identity: String) async throws -> Bool {
            let entries = try await client.list(host: nil)
            return app.windows.isEmpty && entries.count == 1 && entries.contains {
                $0.workspace_id == identity && !$0.attached && !$0.exited && $0.pane_count == 5
            }
        }
        func wait(_ filename: String, whileDetached identity: String? = nil) async throws {
            for _ in 0..<900 {
                if let identity {
                    guard try await detached(identity) else { throw AkittyError.core("Unexpected project writer") }
                }
                for id in 1...5 where FileManager.default.fileExists(atPath: path + "/failed-\(id)") {
                    XCTFail("The \(roles[id - 1]) pane failed before \(filename)")
                    throw AkittyError.core("Project client or shell failed")
                }
                if FileManager.default.fileExists(atPath: path + "/" + filename) { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw AkittyError.core("Missing project checkpoint \(filename)")
        }
        func release(_ turn: Int) throws {
            try Data().write(to: project.appendingPathComponent("run-\(turn)"), options: .withoutOverwriting)
        }
        func check(_ owner: TerminalWindow, _ checkpoint: ProjectCheckpoint, through turn: Int) async throws {
            try checkpoint.verify(daemon: daemon)
            for view in owner.panes.map(\.terminal) {
                let pane = try XCTUnwrap(view.session.workspacePane)
                let pid = try XCTUnwrap(checkpoint.shells[pane.id]).pid
                XCTAssertEqual(pane.attachment.workspaceID, checkpoint.identity)
                XCTAssertFalse(view.session.acceptsLocalAgentRequests)
                let expected = (1...turn).map { "OK-\(roles[Int(pane.id) - 1])-\($0)" }
                let last = try XCTUnwrap(expected.last)
                let screen = try await waitForScreen(view) {
                    $0.text.contains(last) && (turn != 3 || $0.text.contains("END-\(pane.id)-\(pid)"))
                }
                let actual = screen.lines.map { $0.trimmingCharacters(in: .whitespaces) }
                XCTAssertEqual(actual.filter { $0.hasPrefix("OK-") }, expected)
                XCTAssertEqual(actual.filter { $0.hasPrefix("BEGIN-") }, ["BEGIN-\(pane.id)-\(pid)"])
                XCTAssertEqual(actual.filter { $0.hasPrefix("END-") }, turn == 3 ? ["END-\(pane.id)-\(pid)"] : [])
            }
            let data = try Data(contentsOf: project.appendingPathComponent("report-\(turn)"))
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(result["rounds"] as? Int, 1000)
            XCTAssertEqual(result["assessment"] as? String, "within budget")
        }
        let checkpoint: ProjectCheckpoint
        if mode == "interrupt" {
            checkpoint = try await interruptProjectHost(project, client: client, helper: helper, environment: env, daemon: daemon)
            app.loadPaneLabels(directory: labelDirectory)
            try await settleLabels(app)
        } else {
            app.loadPaneLabels(directory: labelDirectory)
            try await settleLabels(app)
            let opening = try await client.open(target, create: true, directory: path, instance: nil,
                                                allowRequests: false, preferences: .init(), starter: .five)
            let first = try app.showWorkspaceTerminal(opening)
            try await waitForLayout(first, count: 5)
            guard first.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3, 4], [5]] else {
                throw AkittyError.core("Unexpected five-shell layout")
            }
            let identity = try XCTUnwrap(first.active?.session.workspacePane?.attachment.workspaceID)
            var shells = [UInt32: ProjectCheckpoint.Shell]()
            for view in first.panes.map(\.terminal) {
                let id = try XCTUnwrap(view.session.workspacePane?.id)
                XCTAssertFalse(view.session.acceptsLocalAgentRequests)
                view.send("role=\(id) && . ./start\r")
                let screen = try await waitForScreen(view) { $0.lines.contains { $0.hasPrefix("BEGIN-\(id)-") } }
                let line = try XCTUnwrap(screen.lines.first { $0.hasPrefix("BEGIN-\(id)-") })
                let pid = try XCTUnwrap(pid_t(line.dropFirst("BEGIN-\(id)-".count).prefix { $0.isNumber }))
                shells[id] = try ProjectCheckpoint.Shell(pid: pid, daemon: daemon)
            }
            first.selectTab(at: 1)
            first.focus(try XCTUnwrap(first.panes.first { $0.terminal.session.workspacePane?.id == 4 }?.terminal))
            for view in first.panes.map(\.terminal) {
                let key = try XCTUnwrap(WorkspacePaneLabels.Key(view.session))
                if key.pane == 3 { try app.setPaneLabel(temporary, for: key, remember: false) }
                if key.pane == 4 { try app.setPaneLabel(saved, for: key, remember: true) }
            }
            try await settleLabels(app)
            let snapshot = try Data(contentsOf: labelDirectory.appendingPathComponent("pane-labels.json"))
            XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains(temporary))
            XCTAssertTrue(first.tabChips[1].label.contains("[\(saved)]"))
            checkpoint = ProjectCheckpoint(identity: identity, writer: getpid(), shells: shells)
            try await wait("held-1")
            // The Codex request is still in flight. Make the test runner the
            // leftmost split without restarting either of its neighbours.
            let codex = first.panes[2].terminal, tests = first.panes[3].terminal
            let references = Set(app.workspaceEntities().map(\.id))
            first.focus(codex)
            XCTAssertTrue(first.moveWorkspacePane(.newTab))
            XCTAssertEqual(first.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [4], [3], [5]])
            XCTAssertTrue(first.moveWorkspacePane(.right))
            XCTAssertEqual(first.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [4], [5, 3]])
            XCTAssertTrue(first.moveWorkspacePane(.left))
            XCTAssertEqual(first.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [4, 3], [5]])
            XCTAssertTrue(first.active === codex)
            XCTAssertEqual(Set(app.workspaceEntities().map(\.id)), references)
            XCTAssertEqual(app.workspacePaneLabels.label(for: codex.session), temporary)
            first.focus(tests)
            XCTAssertTrue(first.tabChips[1].label.contains("[\(saved)]"))
            try checkpoint.verify(daemon: daemon)
            try release(1)
            try await wait("held-2")
            try await check(first, checkpoint, through: 1)
            if mode == "writer" {
                guard testRun?.failureCount == 0 else { throw AkittyError.core("First round failed") }
                try await checkpoint.beforeInterruption(in: project)
            }
            first.window?.close()
        }
        let identity = checkpoint.identity
        for _ in 0..<200 {
            if try await detached(identity) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard try await detached(identity) else { throw AkittyError.core("Project still attached") }
        try checkpoint.verify(daemon: daemon)
        try release(2)
        try await wait("held-3", whileDetached: identity)
        guard try await detached(identity) else { throw AkittyError.core("Unexpected project writer") }
        try checkpoint.verify(daemon: daemon)
        let group = try await client.open(target, create: false, directory: nil, instance: nil,
                                          workspaceID: identity, allowRequests: false, preferences: .init())
        let restored = try app.showWorkspaceTerminal(group)
        try await waitForLayout(restored, count: 5)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [4, 3], [5]])
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 4)
        XCTAssertTrue(restored.tabChips[1].label.contains("[\(saved)]"))
        for view in restored.panes.map(\.terminal) {
            let pane = try XCTUnwrap(view.session.workspacePane)
            let expected = pane.id == 4 ? saved : (mode == "detach" && pane.id == 3 ? temporary : nil)
            XCTAssertEqual(app.workspacePaneLabels.label(for: view.session), expected)
        }
        try await check(restored, checkpoint, through: 2)
        try release(3)
        for id in 1...5 { try await wait("done-\(id)") }
        try await check(restored, checkpoint, through: 3)
        let session = try XCTUnwrap(restored.active).session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
        let remaining = try await client.list(host: nil)
        XCTAssertTrue(remaining.isEmpty)
        print("Verified five project shells across \(mode), three turns and the original workspace identity.")
    }
}
#endif
