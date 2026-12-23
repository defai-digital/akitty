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
        let clients = environment["AKITTY_TEST_SSH_CLIENTS"] == "1"
        func trial(_ tag: String, marker: String) -> String {
            // Linux prepares only these fixture paths. Its independent check
            // reads the CLI result and proof file after the last turn.
            "sh \"$HOME/\(tag)/run\" && printf '\\n%s%s\\n' AGENT_ \(marker)\r"
        }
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
        XCTAssertTrue(window.canSplitWorkspaceBelow)
        window.splitWorkspaceBelow()
        try await waitForLayout(window, count: 3)
        let lower = try XCTUnwrap(window.active)
        XCTAssertEqual(lower.session.workspacePane?.id, 3)
        XCTAssertNil(lower.sshReview)
        let column = try XCTUnwrap(lower.superview?.superview as? WorkspaceSplitView)
        XCTAssertFalse(column.isVertical)
        column.setPosition((column.bounds.height - column.dividerThickness) * 0.35, ofDividerAt: 0)
        window.window?.layoutIfNeeded()
        let stacked = try XCTUnwrap(window.workspaceLayout()?.tabs.last)
        XCTAssertEqual(stacked.panes, [2, 3])
        XCTAssertEqual(stacked.rowWeights?.map(\.count), [2])
        lower.send("printf '\\n%s%s\\n' LOWER_ \"$$\"\r")
        let lowerScreen = try await waitForScreen(lower) { $0.lines.contains { $0.hasPrefix("LOWER_") } }
        let lowerID = try XCTUnwrap(lowerScreen.lines.first { $0.hasPrefix("LOWER_") }).trimmingCharacters(in: .whitespaces)
        XCTAssertNotNil(Int(lowerID.dropFirst(6)))
        // Use the real Linux writer with a private phone panel. No public tunnel.
        let phone = RemoteControlController(candidates: { window.panes.map(\.terminal) },
                                            makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop() }
        XCTAssertTrue(lower.canShareWithPhone)
        phone.start(for: lower, anchor: nil)
        XCTAssertTrue(phone.isSharing(lower))
        XCTAssertFalse(phone.isSharing(first))
        XCTAssertEqual(lower.sendFromPhone("printf '\\n%s%s\\n' PHONE_ SSH", paste: true), .sent)
        XCTAssertEqual(lower.sendFromPhone("\r", paste: false), .sent)
        _ = try await waitForScreen(lower) { $0.lines.contains { $0.hasPrefix("PHONE_SSH") } }
        let history = await withCheckedContinuation { continuation in
            lower.phoneHistory { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(history?.contains("PHONE_SSH") == true)
        XCTAssertFalse(first.snapshot?.text.contains("PHONE_SSH") == true)
        phone.stop()
        XCTAssertFalse(lower.session.workspaceDisconnected)
        window.window?.makeKeyAndOrderFront(nil)
        let list = try await ListWorkspacePanesIntent().perform()
        XCTAssertEqual(list.value?.count, 3)
        let selected = try XCTUnwrap(list.value?.first { $0.name == "linux-test · Pane 1" })
        let sibling = try XCTUnwrap(list.value?.first { $0.name == "linux-test · Pane 2" })
        let otherStatus = GetWorkspacePaneStatusIntent()
        otherStatus.pane = sibling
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
        let command = clients ? "printf x >> decision-check" : "touch /tmp/no-execution"
        func review(_ agent: String, tag: String) throws -> (NSWindow, SSHPermission) {
            let sheet = try XCTUnwrap(host.attachedSheet)
            let pending = try XCTUnwrap(first.sshReview?.current)
            guard pending.request.agent == agent, pending.request.command == command,
                  !clients || pending.request.cwd?.hasSuffix("/" + tag) == true,
                  pending.reference.target == target, pending.reference.pane == 1,
                  sheet.defaultButtonCell?.title == "Deny" else {
                throw AkittyError.core("Unexpected approval context for " + tag)
            }
            return (sheet, pending)
        }
        var choices = [("claude-code", "deny"), ("codex", "allow")]
        if clients { choices += [("codex", "deny"), ("claude-code", "allow")] }
        for (agent, answer) in choices {
            let tag = agent + "-" + answer
            let marker = clients ? "AGENT_" + tag : "HOOK_" + answer
            if clients {
                first.send(trial(tag, marker: tag))
            } else {
                first.send("printf '%s' '\(event)' | akitty-workspace permission-hook \(agent) | grep -q '\"behavior\":\"\(answer)\"' && test ! -e /tmp/no-execution && printf '\\n%s%s\\n' HOOK_ \(answer)\r")
            }
            try await waitForSSH("permission sheet") { host.attachedSheet != nil }
            let (sheet, pending) = try review(agent, tag: tag)
            let inputs = first.inputCount
            XCTAssertEqual(first.sendFromPhone("x", paste: false), .pendingReview)
            XCTAssertEqual(first.sendFromPhone("x", paste: true), .pendingReview)
            XCTAssertEqual(first.inputCount, inputs)
            XCTAssertEqual(window.tabChips[0].workspaceSummary?.mark, .pending(1))
            XCTAssertTrue(window.tabChips[0].accessibilityLabel()?.contains("Pane 1, 1 pending review") == true)
            XCTAssertFalse(window.tabChips[0].toolTip?.contains(command) == true)
            XCTAssertNil(window.tabChips[1].workspaceSummary)
            XCTAssertEqual(window.workspaceBar?.pending.title, "1 pending")
            let read = try await status.perform()
            XCTAssertEqual(read.value?.id, selected.id)
            XCTAssertFalse(try XCTUnwrap(read.value).summary.contains(command))
            let background = try await otherStatus.perform()
            XCTAssertEqual(background.value?.id, sibling.id)
            XCTAssertFalse(try XCTUnwrap(background.value).summary.contains(command))
            XCTAssertTrue(window.active === first, "Inspecting a sibling must leave the review target focused")
            let whilePending = try await ListWorkspacePanesIntent().perform()
            XCTAssertEqual(whilePending.value?.map(\.id), list.value?.map(\.id))
            guard first.sshReview?.current === pending, host.attachedSheet === sheet,
                  service.pendingApprovalCount == 1, window.active === first else {
                return XCTFail("A read-only action changed a pending review")
            }
            host.endSheet(sheet, returnCode: answer == "allow" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            try await waitForSSH("hook reply") {
                host.attachedSheet == nil && first.snapshot?.lines.contains { $0.hasPrefix(marker) } == true
            }
            XCTAssertEqual(service.historyRows().first?.phase, answer == "allow" ? .allowed : .denied)
            XCTAssertNil(window.tabChips[0].workspaceSummary)
            XCTAssertEqual(window.workspaceBar?.pending.isHidden, true)
        }
        for reason in ["reclaim", "detach"] {
            if clients {
                first.send(trial(reason, marker: reason))
            } else {
                first.send("printf '%s' '\(event)' | akitty-workspace permission-hook codex > /tmp/decision && test ! -s /tmp/decision && test ! -e /tmp/no-execution && printf '\\n%s%s\\n' CANCELLED_ \(reason)\r")
            }
            try await waitForSSH("pending review before " + reason) { host.attachedSheet != nil }
            _ = try review(clients && reason == "reclaim" ? "claude-code" : "codex", tag: reason)
            let pending = try XCTUnwrap(service.historyRows().first?.key)
            if reason == "reclaim" { first.reclaimAgentControl(nil) } else { host.close() }
            try await waitForSSH("cancelled review") { !service.hasActiveRequest && first.sshReview == nil }
            XCTAssertFalse(service.showApproval(for: pending))
            XCTAssertEqual(service.historyRows().first?.phase, .cancelled)
            if reason == "reclaim" {
                try await waitForSSH("withdrawal without a decision") {
                    host.attachedSheet == nil && first.snapshot?.lines.contains {
                        $0.hasPrefix(clients ? "AGENT_reclaim" : "CANCELLED_reclaim")
                    } == true
                }
                XCTAssertTrue(writer.isConnected)
                try SSHWorkspaceReview.start(in: first, service: service, writer: writer)
                try await waitForSSH("new review connection") { first.sshReview?.connected == true }
            }
        }
        let entry = try await detachedEntry(client, target: target)
        XCTAssertEqual(entry.pane_count, 3)
        let lease = try await RemoteWorkspaceLease.acquire(entry, host: target.host, client: client) { layout in
            XCTAssertEqual(layout.ids, [1, 2, 3])
            return [3]
        }
        try phone.startBackground(lease) { _ in XCTFail("Unexpected Mac takeover") }
        let background = try XCTUnwrap(lease.panes.first)
        XCTAssertTrue(phone.isSharing(background))
        XCTAssertEqual(phone.sharedPaneCount, 1)
        XCTAssertNil(background.sshReview)
        XCTAssertEqual(background.sendFromPhone("printf '\\nBG_%d\\n' \"$$\"\r", paste: false), .sent)
        _ = try await waitForScreen(background) { $0.lines.contains { $0.hasPrefix("BG_" + lowerID.dropFirst(6)) } }
        phone.stop()
        let released = try await detachedEntry(client, target: target)
        XCTAssertEqual(released.workspace_id, entry.workspace_id)
        let picker = WorkspaceApprovalTests.Picker([true, true], target: target)
        defer { picker.stop() }
        let attached = try await AttachWorkspaceIntent().perform()
        XCTAssertEqual(picker.dialogs, ["workspace-host-dialog", "workspace-picker-dialog"])
        let restored = try XCTUnwrap(app.windows.last)
        try await waitForLayout(restored, count: 3)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.last, stacked)
        let restoredLower = try XCTUnwrap(restored.panes.last?.terminal)
        XCTAssertEqual(restoredLower.session.workspacePane?.id, 3)
        restoredLower.send("printf '\\n%s%s\\n' AGAIN_ \"$$\"\r")
        _ = try await waitForScreen(restoredLower) { $0.lines.contains { $0.hasPrefix("AGAIN_" + lowerID.dropFirst(6)) } }
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.sshReview == nil && !$0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertEqual(restored.workspace, target)
        let current = try await WorkspacePaneEntityQuery().allEntities()
        XCTAssertEqual(current.count, 3)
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
            pane.snapshot?.lines.contains { $0.hasPrefix(clients ? "AGENT_detach" : "CANCELLED_detach") } == true
        }
        if clients {
            pane.send(trial("after-attach", marker: "off"))
            try await waitForSSH("ordinary agent fallback with review off") {
                pane.snapshot?.lines.contains { $0.hasPrefix("AGENT_off") } == true
            }
            XCTAssertNil(pane.sshReview)
            XCTAssertNil(restored.window?.attachedSheet)
        }
        pane.send("sleep 1; printf '\\n%s%s\\n' RESTORED_ \"$$\"\r")
        try await waitForSSH("same shell after attaching") {
            pane.snapshot?.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "RESTORED_" + identity.dropFirst(5) } == true
        }
        XCTAssertTrue(pane.hasWorkspaceUpdateSource)
        XCTAssertEqual(service.pendingApprovalCount, 0)
        picker.stop()
        let session = try await checkSSHHistoryAfterDisconnect(in: restored, client: client, app: app,
                                                              shell: String(identity.dropFirst(5)))
        _ = try await LocalSocket.blocking { try session.endWorkspace() }
    }

    @MainActor private func checkSSHHistoryAfterDisconnect(in owner: TerminalWindow, client: WorkspaceClient,
                                                            app: AkittyApplication, shell: String) async throws -> TerminalSession {
        let pane = try XCTUnwrap(owner.active), target = try XCTUnwrap(owner.workspace)
        let attachment = try XCTUnwrap(pane.session.workspacePane?.attachment)
        let identity = try XCTUnwrap(attachment.workspaceID)
        let saved = try XCTUnwrap(owner.workspaceLayout())
        let phone = RemoteControlController(candidates: { owner.panes.map(\.terminal) },
                                            makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop() }
        phone.start(for: pane, anchor: nil)
        let sibling = try XCTUnwrap(owner.panes.first { $0.terminal !== pane }?.terminal)
        phone.add(sibling, anchor: nil)
        XCTAssertEqual(phone.sharedPaneCount, 2)
        owner.window?.makeKeyAndOrderFront(nil)
        let count = max(128, (pane.snapshot?.rows ?? 24) * 3)
        pane.send("""
            printf '\\n%s%s\\n' BEFORE_ LOSS; sleep 2; \
            i=1; while [ "$i" -le \(count) ]; do printf 'ssh-row-%04d\\n' "$i"; i=$((i+1)); done; \
            printf 'RESUMED_%s\\n' "$$"\r
            """)
        try await waitForSSH("marker before writer loss") {
            pane.snapshot?.lines.contains { $0.hasPrefix("BEFORE_LOSS") } == true
        }
        let frozen = try XCTUnwrap(pane.snapshot)
        attachment.disconnect()
        try await waitForSSH("all disconnected panes") {
            owner.panes.allSatisfy { $0.terminal.workspaceDisconnectReported }
        }
        XCTAssertFalse(phone.isActive)
        XCTAssertFalse(phone.isSharing(sibling))
        XCTAssertEqual(pane.sendFromPhone("x", paste: false), .unavailable)
        let window = try XCTUnwrap(owner.window), bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertEqual(bar.location.stringValue, "SSH")
        bar.lastScreen.performClick(nil)
        let field = try lastScreenField(in: window)
        XCTAssertEqual(field.string, frozen.text)
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await Task.sleep(for: .seconds(2))
        let listings = try await client.list(host: target.host)
        XCTAssertTrue(listings.contains { $0.workspace_id == identity && !$0.attached && $0.pane_count == saved.ids.count })
        XCTAssertEqual(pane.snapshot?.lines, frozen.lines)
        let picker = WorkspaceApprovalTests.Picker([true, true], target: target, mode: .reattach(localReview: nil), in: window)
        defer { picker.stop() }
        XCTAssertEqual(bar.attach.title, "Reattach…")
        bar.attach.performClick(nil)
        try await waitForSSH("targeted SSH reattachment") {
            !app.choosingWorkspace && app.windows.contains { $0.workspace == target && $0 !== owner }
        }
        XCTAssertEqual(picker.dialogs, ["workspace-reconnect-dialog", "workspace-picker-dialog"])
        let restored = try XCTUnwrap(app.windows.first { $0.workspace == target && $0 !== owner })
        XCTAssertFalse(app.windows.contains { $0 === owner })
        XCTAssertEqual(restored.active?.session.workspacePane?.attachment.workspaceID, identity)
        try await waitForLayout(restored, count: saved.ids.count)
        XCTAssertEqual(restored.workspaceLayout(), saved)
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.sshReview == nil })
        let live = try XCTUnwrap(restored.active)
        let latest = try await waitForScreen(live) { $0.lines.contains { $0.hasPrefix("RESUMED_" + shell) } }
        XCTAssertTrue(live.canShareWithPhone)
        XCTAssertFalse(phone.isSharing(live))
        XCTAssertNil(live.onRemoteSnapshot)
        let lines = try await readWorkspacePages(live, from: min(latest.history, count + 2))
        let numbered = lines.filter { $0.hasPrefix("ssh-row-") }.map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(numbered, (1...count).map { String(format: "ssh-row-%04d", $0) })
        return live.session
    }
}
