import AppKit
import AppIntents
import XCTest
@testable import AgentIPC
@testable import AkittyKit

extension WorkspaceTests {
    private var compiledForOfflineSSH: Bool {
        #if DEBUG && AKITTY_SSH_FIXTURE
        true
        #else
        false
        #endif
    }

    @MainActor private func waitForSSH(_ description: String, _ ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw AkittyError.core("Timed out waiting for " + description)
    }

    @MainActor func testAppIntentsAndSSHReviewWithLinuxPTY() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["AKITTY_TEST_SSH_CONFIG"] != nil else {
            throw XCTSkip("Run scripts/test-workspace-ssh-mac.sh to test the Linux SSH helper with AppKit.")
        }
        guard compiledForOfflineSSH else { return XCTFail("Use the isolated SSH fixture build.") }
        _ = NSApplication.shared
        let client = WorkspaceClient(environment: environment)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("linux-events-\(UUID().uuidString)")
        let app = AkittyApplication(workspaceClient: client, eventStore: AgentEventStore(directory: root))
        let previous = NSApp.delegate
        NSApp.delegate = app
        let service = app.agentRequests
        service.cooldownInterval = 0
        defer {
            service.stop()
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
            try? FileManager.default.removeItem(at: root)
        }
        let target = WorkspaceTarget(host: "akittycheck@127.0.0.1", name: "linux-test")
        let opening = try await client.open(target, create: true, directory: nil, instance: nil,
                                            allowRequests: false, preferences: TerminalPreferences())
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
        XCTAssertFalse(selected.summary.contains("127.0.0.1"))
        XCTAssertFalse(selected.summary.contains("akittycheck"))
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
        let writer = try XCTUnwrap(first.session.sshReviewTransport)
        XCTAssertEqual(writer.sshHost, target.host)
        try await waitForSSH("workspace update subscription") { first.hasWorkspaceUpdateSource }
        // Wait for delayed output without polling the view or sending a second key.
        first.send("stty -echo; sleep 1; printf '\\n%s%s\\n' LIVE_ \"$$\"\r")
        try await waitForSSH("unsolicited shell output") {
            first.snapshot?.lines.contains { $0.hasPrefix("LIVE_") } == true
        }
        let identity = try XCTUnwrap(first.snapshot?.lines.first { $0.hasPrefix("LIVE_") }).trimmingCharacters(in: .whitespaces)
        XCTAssertNotNil(Int(identity.dropFirst(5)))
        try SSHWorkspaceReview.start(in: first, service: service, writer: writer)
        try await waitForSSH("review connection") { first.sshReview?.connected == true }
        let host = try XCTUnwrap(window.window)
        let event = #"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"touch /tmp/no-execution"}}"#
        for (agent, answer) in [("claude-code", "deny"), ("codex", "allow")] {
            first.send("printf '%s' '\(event)' | akitty-workspace permission-hook \(agent) | grep -q '\"behavior\":\"\(answer)\"' && test ! -e /tmp/no-execution && printf '\\n%s%s\\n' HOOK_ \(answer)\r")
            try await waitForSSH("permission sheet") { host.attachedSheet != nil }
            let sheet = try XCTUnwrap(host.attachedSheet)
            XCTAssertEqual(service.pendingApprovalCount, 1)
            XCTAssertEqual(first.sshReview?.current?.request.agent, agent)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            host.endSheet(sheet, returnCode: answer == "allow" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            try await waitForSSH("hook reply") {
                host.attachedSheet == nil && first.snapshot?.lines.contains { $0.hasPrefix("HOOK_" + answer) } == true
            }
            XCTAssertEqual(service.historyRows().first?.phase, answer == "allow" ? .allowed : .denied)
        }
        for reason in ["reclaim", "detach"] {
            first.send("printf '%s' '\(event)' | akitty-workspace permission-hook codex > /tmp/decision && test ! -s /tmp/decision && test ! -e /tmp/no-execution && printf '\\n%s%s\\n' CANCELLED_ \(reason)\r")
            try await waitForSSH("pending review before " + reason) { host.attachedSheet != nil }
            let pending = try XCTUnwrap(service.historyRows().first?.key)
            if reason == "reclaim" { first.reclaimAgentControl(nil) } else { host.close() }
            try await waitForSSH("cancelled review") { !service.hasActiveRequest && first.sshReview == nil }
            XCTAssertFalse(service.showApproval(for: pending))
            XCTAssertEqual(service.historyRows().first?.phase, .cancelled)
            if reason == "reclaim" {
                try await waitForSSH("withdrawal without a decision") {
                    host.attachedSheet == nil && first.snapshot?.lines.contains { $0.hasPrefix("CANCELLED_reclaim") } == true
                }
                XCTAssertTrue(writer.isConnected)
                try SSHWorkspaceReview.start(in: first, service: service, writer: writer)
                try await waitForSSH("new review connection") { first.sshReview?.connected == true }
            }
        }
        var detached = false
        for _ in 0..<20 {
            let listings = try await client.list(host: target.host)
            if listings.contains(where: { $0.name == target.name && !$0.attached && $0.pane_count == 2 }) {
                detached = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard detached else { return XCTFail("Expected a detached two-pane workspace on the Linux host.") }
        let picker = WorkspaceApprovalTests.Picker([true, true], target: target)
        defer { picker.stop() }
        let attached = try await AttachWorkspaceIntent().perform()
        XCTAssertEqual(picker.dialogs, ["workspace-host-dialog", "workspace-picker-dialog"])
        let restored = try XCTUnwrap(app.windows.last)
        try await waitForLayout(restored, count: 2)
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.sshReview == nil && !$0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertEqual(restored.workspace, target)
        let current = try await WorkspacePaneEntityQuery().allEntities()
        XCTAssertEqual(current.count, 2)
        XCTAssertEqual(attached.value?.map(\.id), current.map(\.id))
        XCTAssertTrue(current.allSatisfy { $0.connection == "SSH" })
        XCTAssertFalse(current.contains { $0.id == selected.id })
        XCTAssertThrowsError(try app.resolveWorkspaceIntent(selected.id))
        let pane = try XCTUnwrap(restored.active)
        // The initial snapshot can arrive before the sibling SSH handshakes.
        try await waitForSSH("restored workspace subscriptions") {
            restored.panes.allSatisfy { $0.terminal.hasWorkspaceUpdateSource }
        }
        try await waitForSSH("withdrawal on detach") {
            pane.snapshot?.lines.contains { $0.hasPrefix("CANCELLED_detach") } == true
        }
        pane.send("sleep 1; printf '\\n%s%s\\n' RESTORED_ \"$$\"\r")
        try await waitForSSH("same shell after attaching") {
            pane.snapshot?.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "RESTORED_" + identity.dropFirst(5) } == true
        }
        XCTAssertTrue(pane.hasWorkspaceUpdateSource)
        XCTAssertEqual(service.pendingApprovalCount, 0)
        let session = pane.session
        _ = try await LocalSocket.blocking { try session.endWorkspace() }
    }
}
