import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testWorkspaceWindowSizeChecksBoundsAndFitsTheCurrentDisplay() throws {
        typealias Size = WorkspaceLayout.WindowSize
        let flat = Data(#"{"selected":1,"tabs":[{"panes":[1],"focused":1,"weights":[1]}]}"#.utf8)
        var layout = try JSONDecoder().decode(WorkspaceLayout.self, from: flat)
        XCTAssertNil(layout.windowSize)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(layout), as: UTF8.self).contains("window_size"))
        for size in [Size(width: 399, height: 250), Size(width: 400, height: 249),
                     Size(width: 16_385, height: 542), Size(width: 768, height: 16_385)] {
            layout.windowSize = size
            XCTAssertThrowsError(try layout.validate())
        }
        let maximum = Size(width: 16_384, height: 16_384)
        layout.windowSize = maximum
        try layout.validate()
        let data = try JSONEncoder().encode(layout)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""window_size""#))
        XCTAssertEqual(try JSONDecoder().decode(WorkspaceLayout.self, from: data), layout)
        let available = NSSize(width: 812.5, height: 570)
        XCTAssertEqual(WindowLayoutGeometry.workspaceContentSize(maximum, available: available), NSSize(width: 812, height: 570))
        XCTAssertEqual(WindowLayoutGeometry.workspaceContentSize(maximum, available: nil), NSSize(width: 1000, height: 650))
        let minimum = Size(width: 400, height: 250)
        XCTAssertEqual(WindowLayoutGeometry.workspaceContentSize(minimum, available: available), WindowLayoutGeometry.minimumSize)
        let split = try XCTUnwrap(layout.addingPane(2, relativeTo: 1, placement: .below))
        let moved = try XCTUnwrap(split.movingSelectedPane(.newTab))
        XCTAssertEqual(moved.windowSize, maximum)
        XCTAssertEqual(moved.removingPanes([2]), layout)
    }

    func testOldAndRemoteWritersNeverAcceptOrSendLocalWindowSizes() async throws {
        let identity = String(repeating: "a", count: 64)
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        for host: String? in [nil, "build"] {
            let target = WorkspaceTarget(host: host, name: "project")
            var layout = WorkspaceLayout(selected: 1, tabs: [.init(panes: [1], focused: 1, weights: [1])])
            func reply() throws -> Data {
                var fields: [String: Any] = ["workspace_id": identity,
                    "layout": try JSONSerialization.jsonObject(with: JSONEncoder().encode(layout))]
                if host != nil { fields["supports_window_size"] = true }
                return try JSONSerialization.data(withJSONObject: fields)
            }
            let connection = try editConnection(reply: "{}", log: log)
            defer { connection.disconnect() }
            let opening = try WorkspaceAttachment.open(target, data: connection, response: reply())
            defer { opening.discard() }
            let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
            XCTAssertFalse(writer.supportsWindowSize)
            layout.windowSize = .init(width: 748, height: 480)
            XCTAssertThrowsError(try writer.save(layout))
            let unexpected = try editConnection(reply: "{}", log: log)
            defer { unexpected.disconnect() }
            let remote = try WorkspaceAttachment.open(target, data: unexpected, response: reply())
            defer { remote.discard() }
            XCTAssertNil(remote.layout?.windowSize)
            XCTAssertEqual(remote.layout, opening.layout)
            let active = try XCTUnwrap(remote.sessions.first?.workspacePane?.attachment)
            try active.save(XCTUnwrap(remote.layout))
            XCTAssertTrue(unexpected.isConnected)
        }
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "save_layout -\nsave_layout -\n")
    }

    @MainActor func testWindowKeepsNewerResizeWhenAnOlderSaveIsRefused() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let window = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 1)
        let initial = try XCTUnwrap(owner.workspaceLayout())
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let resume = log.appendingPathExtension("resume")
        defer {
            try? FileManager.default.removeItem(at: log)
            try? FileManager.default.removeItem(at: resume)
        }
        let connection = try editConnection(reply: "{}", log: log, rejectFirstSizeUntil: resume)
        defer { connection.disconnect() }
        let identity = String(repeating: "a", count: 64)
        let reply = Data(#"{"workspace_id":"\#(identity)","supports_window_size":true,"layout":{"selected":1,"tabs":[{"panes":[1],"focused":1,"weights":[1]}]}}"#.utf8)
        let opening = try WorkspaceAttachment.open(.init(host: nil, name: "size"), data: connection, response: reply)
        defer { opening.discard() }
        let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
        let observer = WorkspaceLayoutController(window: owner, attachment: writer, layout: initial)
        defer { observer.detach() }
        func waitForWrites(_ expected: String) async throws {
            for _ in 0..<200 {
                if (try? String(contentsOf: log, encoding: .utf8)) == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Missing layout saves for \(expected)")
        }
        window.setContentSize(NSSize(width: 701, height: 500))
        observer.changed()
        try await waitForWrites("save_layout 701\n")
        let transition = Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
        owner.windowWillEnterFullScreen(transition)
        window.setContentSize(NSSize(width: 805, height: 585))
        XCTAssertEqual(owner.workspaceLayout()?.windowSize, .init(width: 701, height: 500))
        owner.windowDidFailToEnterFullScreen(window)
        window.setContentSize(NSSize(width: 729, height: 540))
        observer.changed()
        try Data().write(to: resume)
        try await waitForWrites("save_layout 701\nsave_layout 729\n")
    }

    @MainActor func testLocalWindowReattachesWithoutResizingTheShellAtAWrappedPrompt() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "narrow")
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        let opening = try await client.open(target, create: true, directory: nil, instance: nil,
                                            allowRequests: false, preferences: preferences)
        let owner = try app.showWorkspaceTerminal(opening)
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        let window = try XCTUnwrap(owner.window)
        let area = window.screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size }
        let size = NSSize(width: min(768, floor(area?.width ?? 768)), height: min(542, floor(area?.height ?? 542)))
        window.setContentSize(size)
        try await waitForLayout(owner, count: 1)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let view = try XCTUnwrap(owner.active)
        let cols = Int((view.bounds.width - 16) / view.cellSize.width)
        let rows = Int((view.bounds.height - 16) / view.cellSize.height)
        _ = try await waitForScreen(view) { $0.cols == cols && $0.rows == rows }
        // A SIGWINCH at a wrapped /bin/sh prompt can erase the preceding output.
        let prompt = String(repeating: "v", count: cols + 4)
        view.send("PS1='\(prompt)$ '; changed=no; trap 'changed=yes' WINCH; printf '\\nworkspace-pid=%d\\n' \"$$\"\r")
        let before = try await waitForScreen(view) { Self.pid($0) != nil && $0.lines.contains { $0.hasPrefix("vvvv$") } }
        let pid = try XCTUnwrap(Self.pid(before))
        owner.window?.close()
        var detached = false
        for _ in 0..<200 where !detached {
            detached = try await client.list(host: nil).contains { $0.workspace_id == identity && !$0.attached }
            if !detached { try await Task.sleep(for: .milliseconds(20)) }
        }
        guard detached else { return XCTFail("The original window did not detach.") }
        let next = try await client.open(target, create: false, directory: nil, instance: nil, workspaceID: identity,
                                         allowRequests: false, preferences: preferences)
        let restored = try app.showWorkspaceTerminal(next)
        try await waitForLayout(restored, count: 2)
        XCTAssertEqual(restored.window?.contentView?.bounds.size, size)
        let shell = try XCTUnwrap(restored.active)
        _ = try await waitForScreen(shell) { $0.cols == cols && $0.rows == rows && Self.pid($0) == pid }
        shell.send("printf '\\nfirst=%s:%s\\n' \"$$\" \"$changed\"\r")
        let after = try await waitForScreen(shell) { $0.lines.contains { $0.hasPrefix("first=") } }
        XCTAssertTrue(after.lines.contains { $0.hasPrefix("first=\(pid):no") })
        XCTAssertEqual(Self.pid(after), pid)
        XCTAssertEqual(after.cols, cols)
        XCTAssertEqual(after.rows, rows)

        let adjusted = size.width > 500 ? size.width - 72 : size.width + 72
        restored.window?.setContentSize(NSSize(width: adjusted, height: size.height))
        restored.window?.layoutIfNeeded()
        _ = try await waitForScreen(shell) { $0.cols != cols }
        shell.send("printf '\\nsecond=%s:%s\\n' \"$$\" \"$changed\"\r")
        _ = try await waitForScreen(shell) { $0.lines.contains { $0.hasPrefix("second=\(pid):yes") } }
        let session = shell.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
