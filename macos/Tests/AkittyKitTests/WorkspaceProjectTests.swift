#if DEBUG && AKITTY_PROJECT_FIXTURE
import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    /// A response can leave the offline model only after all three clients
    /// have submitted that round's prompt and the native test opens its gate.
    @MainActor func testThreeClientsAndTwoShellsAcrossLocalProjectDetach() async throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["AKITTY_TEST_PROJECT"])
        guard path.range(of: #"^/private/tmp/ak-project\.[a-zA-Z0-9]{8}/project$"#,
                         options: .regularExpression) != nil else {
            throw AkittyError.core("Use scripts/test-workspace-project.sh")
        }
        let project = URL(fileURLWithPath: path)
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "project")
        let opening = try await client.open(target, create: true, directory: path, instance: nil,
                                            allowRequests: false, preferences: .init(), starter: .five)
        let first = try app.showWorkspaceTerminal(opening)
        try await waitForLayout(first, count: 5)
        guard first.workspaceLayout()?.tabs.map(\.panes) == [[1, 2], [3, 4], [5]] else {
            throw AkittyError.core("Unexpected five-shell layout")
        }
        let identity = try XCTUnwrap(first.active?.session.workspacePane?.attachment.workspaceID)
        let roles = ["ax-code", "claude", "codex", "tests", "gate"]
        func detached() async throws -> Bool {
            let entries = try await client.list(host: nil)
            return app.windows.isEmpty && entries.count == 1 && entries.contains {
                $0.workspace_id == identity && !$0.attached && !$0.exited && $0.pane_count == 5
            }
        }
        func wait(_ filename: String, whileDetached: Bool = false) async throws {
            for attempt in 0..<900 {
                if whileDetached && attempt % 5 == 0 {
                    guard try await detached() else { throw AkittyError.core("Unexpected project writer") }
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
        var pids = [UInt32: Int]()
        for view in first.panes.map(\.terminal) {
            let id = try XCTUnwrap(view.session.workspacePane?.id)
            XCTAssertFalse(view.session.acceptsLocalAgentRequests)
            view.send("role=\(id) && . ./start\r")
            let screen = try await waitForScreen(view) { $0.lines.contains { $0.hasPrefix("BEGIN-\(id)-") } }
            let line = try XCTUnwrap(screen.lines.first { $0.hasPrefix("BEGIN-\(id)-") })
            let pid = try XCTUnwrap(Int(line.dropFirst("BEGIN-\(id)-".count).prefix { $0.isNumber }))
            XCTAssertGreaterThan(pid, 1)
            pids[id] = pid
        }
        XCTAssertEqual(Set(pids.values).count, 5)
        first.selectTab(at: 1)
        first.focus(try XCTUnwrap(first.panes.first { $0.terminal.session.workspacePane?.id == 4 }?.terminal))
        func check(_ owner: TerminalWindow, through turn: Int) async throws {
            for view in owner.panes.map(\.terminal) {
                let pane = try XCTUnwrap(view.session.workspacePane)
                let pid = try XCTUnwrap(pids[pane.id])
                XCTAssertEqual(pane.attachment.workspaceID, identity)
                XCTAssertFalse(view.session.acceptsLocalAgentRequests)
                let expected = (1...turn).map { "OK-\(roles[Int(pane.id) - 1])-\($0)" }
                let last = try XCTUnwrap(expected.last)
                let screen = try await waitForScreen(view) {
                    $0.text.contains(last) && (turn != 3 || $0.text.contains("END-\(pane.id)-\(pid)"))
                }
                let actual = screen.lines.map { $0.trimmingCharacters(in: .whitespaces) }
                XCTAssertEqual(actual.filter { $0.hasPrefix("OK-") }, expected)
                XCTAssertTrue(actual.contains("BEGIN-\(pane.id)-\(pid)"))
            }
            let data = try Data(contentsOf: project.appendingPathComponent("report-\(turn)"))
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(result["rounds"] as? Int, 1000)
            XCTAssertEqual(result["assessment"] as? String, "within budget")
        }
        try await wait("held-1")
        try release(1)
        try await wait("held-2")
        try await check(first, through: 1)
        first.window?.close()
        for _ in 0..<200 {
            if try await detached() { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard try await detached() else { throw AkittyError.core("Project still attached") }
        try release(2)
        try await wait("held-3", whileDetached: true)
        guard try await detached() else { throw AkittyError.core("Unexpected project writer") }
        let group = try await client.open(target, create: false, directory: nil, instance: nil,
                                          workspaceID: identity, allowRequests: false, preferences: .init())
        let restored = try app.showWorkspaceTerminal(group)
        try await waitForLayout(restored, count: 5)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [3, 4], [5]])
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 4)
        try await check(restored, through: 2)
        try release(3)
        for id in 1...5 { try await wait("done-\(id)") }
        try await check(restored, through: 3)
        let session = try XCTUnwrap(restored.active).session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
        let remaining = try await client.list(host: nil)
        XCTAssertTrue(remaining.isEmpty)
    }
}
#endif
