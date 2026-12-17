import AppKit
import AppIntents
import XCTest
@testable import AgentIPC
@testable import AkittyKit

/// Only the test target can substitute Docker's offline loopback transport.
/// Use the actual data writer for offers and a separate framed SSH relay for decisions.
private final class LinuxReviewRelay: SSHReviewTransport, @unchecked Sendable {
    static let host = "akittycheck@127.0.0.1"
    let sshHost: String? = LinuxReviewRelay.host
    private let helper: URL
    private let writer: WorkspaceConnection?
    private let socket: FileHandle?
    private let process: Process?

    init(helper: URL, writer: WorkspaceConnection? = nil) throws {
        self.helper = helper
        self.writer = writer
        if writer != nil { socket = nil; process = nil; return }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AkittyError.core("Fixture socketpair failed.") }
        let parent = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        try LocalSocket.configure(parent.fileDescriptor, timeout: 12)
        let relay = Process()
        relay.executableURL = helper
        relay.arguments = ["relay"]
        relay.standardInput = child
        relay.standardOutput = child
        try relay.run()
        socket = parent
        process = relay
    }

    var isConnected: Bool { writer?.isConnected ?? (process?.isRunning == true) }
    func disconnect() {
        if let socket { _ = shutdown(socket.fileDescriptor, SHUT_RDWR) }
        if process?.isRunning == true { process?.terminate() }
    }
    deinit { disconnect() }

    func preparePermissionReview(pane: UInt32) throws -> Data {
        guard let writer, try writer.features().ssh_permission_protocol == 3 else { throw CancellationError() }
        let data = try writer.payload(["op": "prepare_permission_review", "pane": pane], limit: 1024)
        return try JSONSerialization.data(withJSONObject: ["version": 1, "ok": true, "data": JSONSerialization.jsonObject(with: data)])
    }

    func openSSHControl() throws -> any SSHReviewTransport { try LinuxReviewRelay(helper: helper) }

    func permissionRequest(_ request: [String: Any]) throws -> Data {
        guard let socket else { throw CancellationError() }
        let bytes = try JSONSerialization.data(withJSONObject: ["version": 3, "permission": request])
        try LocalSocket.writeFrame(bytes, to: socket.fileDescriptor)
        return try LocalSocket.readFrame(from: socket.fileDescriptor, timeout: 12)
    }
}

extension WorkspaceTests {
    @MainActor func testAppIntentsAndSSHReviewWithLinuxPTY() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["AKITTY_TEST_SSH_RELAY"], environment["AKITTY_TEST_SSH_CONTAINER"] != nil else {
            throw XCTSkip("Run scripts/test-workspace-ssh-mac.sh to test the Linux SSH helper with AppKit.")
        }
        _ = NSApplication.shared
        let helper = URL(fileURLWithPath: path)
        let app = AkittyApplication(), previous = NSApp.delegate
        NSApp.delegate = app
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-events-\(UUID().uuidString)")
        let service = AgentRequests(source: { app.windows.flatMap(\.panes).map(\.terminal) }, store: AgentEventStore(directory: root))
        service.cooldownInterval = 0
        defer {
            service.stop()
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
            try? FileManager.default.removeItem(at: root)
        }
        let target = WorkspaceTarget(host: LinuxReviewRelay.host, name: "linux-test")
        let writer = try WorkspaceConnection(host: nil, helper: helper)
        let opening = try await LocalSocket.blocking {
            let response = try writer.payload(["op": "create_layout", "name": target.name, "shell": "/bin/sh"])
            return try WorkspaceAttachment.open(target, data: writer, response: response)
        }
        let window = try app.showWorkspaceTerminal(opening)
        try await waitForLayout(window, count: 1)
        let first = try XCTUnwrap(window.active)
        window.perform(.newTab)
        try await waitForLayout(window, count: 2)
        XCTAssertFalse(window.active === first)
        let list = try await ListWorkspacePanesIntent().perform()
        XCTAssertEqual(list.value?.count, 2)
        let selected = try XCTUnwrap(list.value?.first { $0.name == "linux-test · Pane 1" })
        XCTAssertEqual(selected.connection, "SSH")
        XCTAssertFalse(selected.summary.contains(LinuxReviewRelay.host))
        let status = GetWorkspacePaneStatusIntent()
        status.pane = selected
        let observed = try await status.perform()
        XCTAssertEqual(observed.value?.id, selected.id)
        XCTAssertFalse(window.active === first, "Background status must preserve focus")
        let focus = FocusWorkspacePaneIntent()
        focus.pane = try XCTUnwrap(observed.value)
        _ = try await focus.perform()
        XCTAssertTrue(window.active === first)
        XCTAssertNil(first.sshReview)
        XCTAssertTrue(try app.terminalEntities().isEmpty)
        let relay = try LinuxReviewRelay(helper: helper, writer: writer)
        try SSHWorkspaceReview.start(in: first, service: service, writer: relay)
        for _ in 0..<500 where first.sshReview?.connected != true { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(first.sshReview?.connected == true)
        let host = try XCTUnwrap(window.window)
        for (agent, answer) in [("claude-code", "deny"), ("codex", "allow")] {
            let event = #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"touch /tmp/no-execution"}}"#
            first.send("printf '%s' '\(event)' | akitty-workspace permission-hook \(agent) | grep -q '\"behavior\":\"\(answer)\"' && test ! -e /tmp/no-execution && printf '\\n%s%s\\n' HOOK_ \(answer)\r")
            for _ in 0..<500 where host.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let sheet = try XCTUnwrap(host.attachedSheet)
            XCTAssertEqual(service.pendingApprovalCount, 1)
            XCTAssertEqual(first.sshReview?.current?.request.agent, agent)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            host.endSheet(sheet, returnCode: answer == "allow" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            _ = try await waitForScreen(first) { $0.lines.contains { $0.hasPrefix("HOOK_" + answer) } }
            XCTAssertEqual(service.historyRows().first?.phase, answer == "allow" ? .allowed : .denied)
        }
        host.close()
        XCTAssertNil(first.sshReview)
        let restored = try await reattach(app, helper: helper, env: environment, target: target)
        XCTAssertNil(restored.active?.sshReview)
        let current = try await WorkspacePaneEntityQuery().allEntities()
        XCTAssertEqual(current.count, 2)
        XCTAssertFalse(current.contains { $0.id == selected.id })
        XCTAssertThrowsError(try app.resolveWorkspaceIntent(selected.id))
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await LocalSocket.blocking { try session.endWorkspace() }
    }
}
