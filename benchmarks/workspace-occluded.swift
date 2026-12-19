import AppKit
import Darwin
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testRepeatedCloseOnOccludedDisplay() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "close-checks")
        let output = try XCTUnwrap(ProcessInfo.processInfo.environment["AK_CLOSE_RECORD"])
        let report = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
        defer { try? report.close() }
        let clock = ContinuousClock()
        let started = clock.now
        var original: String?
        var pids = [UInt32: Int]()
        let rounds = 1000
        for round in 1...rounds {
            let group = try await client.open(target, create: round == 1, directory: nil, instance: nil, workspaceID: original,
                                              allowRequests: false, preferences: .init(), starter: round == 1 ? .five : nil)
            let owner = try app.showWorkspaceTerminal(group)
            try await waitForLayout(owner, count: 5)
            let host = try XCTUnwrap(owner.window)
            XCTAssertTrue(host.isVisible)
            XCTAssertEqual(host.animationBehavior, .default)
            XCTAssertTrue(host.firstResponder === owner.active)
            XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1,2], [3,4], [5]])
            for pane in owner.panes {
                let descriptor = try XCTUnwrap(pane.terminal.session.workspacePane)
                let identity = descriptor.attachment.workspaceID
                if let original { XCTAssertEqual(original, identity) } else { original = identity }
                pane.terminal.send("printf '\\nC\(descriptor.id)-\(round)-%s\\n' \"$$\"\r")
            }
            for pane in owner.panes {
                let view = pane.terminal
                let id = try XCTUnwrap(view.session.workspacePane?.id)
                let prefix = "C\(id)-\(round)-"
                let visible = try await waitForScreen(view) { screen in
                    screen.lines.contains { $0.hasPrefix(prefix) }
                }
                let line = try XCTUnwrap(visible.lines.first { $0.hasPrefix(prefix) })
                let pid = try XCTUnwrap(Int(line.trimmingCharacters(in: .whitespaces).dropFirst(prefix.count)))
                if round == 1 { pids[id] = pid } else { XCTAssertEqual(pids[id], pid) }
            }
            guard Set(pids.values).count == 5, testRun?.failureCount == 0 else {
                throw AkittyError.core("Missing pane or failed layout check")
            }
            guard !host.occlusionState.contains(.visible) else {
                throw AkittyError.core("The test window is now visible")
            }
            let start = clock.now
            host.close()
            XCTAssertEqual(host.animationBehavior, .none)
            XCTAssertTrue(app.windows.isEmpty)
            var attached = true
            for _ in 0..<150 {
                let entries = try await client.list(host: nil)
                guard entries.count == 1, let entry = entries.first,
                      entry.workspace_id == original, entry.pane_count == 5, !entry.exited else {
                    throw AkittyError.core("The original workspace did not survive")
                }
                if !entry.attached { attached = false; break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let delay = start.duration(to: clock.now).components
            guard !attached, testRun?.failureCount == 0 else { throw AkittyError.core("Window did not detach") }
            try await Task.sleep(for: .milliseconds(100))
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            XCTAssertEqual(proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size), size)
            let ns = delay.seconds * 1_000_000_000 + delay.attoseconds / 1_000_000_000
            let elapsed = started.duration(to: clock.now).components
            let since = elapsed.seconds * 1_000_000_000 + elapsed.attoseconds / 1_000_000_000
            let text = "\(round)\t\(since)\t\(ns)\t\(info.pti_threadnum)\t\(info.pti_resident_size / 1024)\n"
            try report.write(contentsOf: Data(text.utf8))
        }
        let last = try await client.open(target, create: false, directory: nil, instance: nil, workspaceID: original,
                                         allowRequests: false, preferences: .init())
        let session = try XCTUnwrap(last.sessions.first)
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
        let remaining = try await client.list(host: nil)
        XCTAssertTrue(remaining.isEmpty)
    }
}
