import AppKit
import AppIntents
import XCTest
@testable import AkittyKit

/// The Linux tests exercise the real network path. These fixtures
/// drive AppKit with replies from a deterministic, independent control channel.
private final class ReviewLink: SSHReviewTransport, @unchecked Sendable {
    static let host = "dev@build.example"
    static let instance = String(repeating: "a", count: 64)
    static let attachment = String(repeating: "b", count: 64)
    static let key = String(repeating: "c", count: 64)
    static let first = String(repeating: "d", count: 64)
    static let second = String(repeating: "e", count: 64)
    static let command = "printf 'PRIVATE-é'"
    let sshHost: String?
    private let child: ReviewLink?
    private let instance: String
    private let attachment: String
    private let lock = NSLock()
    private var messages: [[String: Any]] = []
    private var disconnected = false
    private var waiting: [String: Any]?
    private var current = true
    private let loseReply: Bool
    private let receipt: String
    private let decisionReceipt: String?
    private var usedMainThread = false

    init(_ child: ReviewLink? = nil, host: String = host, instance: String = instance, attachment: String = attachment,
         loseReply: Bool = false, receipt: String = "unknown", decisionReceipt: String? = nil) {
        self.child = child
        sshHost = host
        self.instance = instance
        self.attachment = attachment
        self.loseReply = loseReply
        self.receipt = receipt
        self.decisionReceipt = decisionReceipt
    }

    var isConnected: Bool { lock.withLock { !disconnected } }
    func disconnect() { lock.withLock { disconnected = true } }
    func withdraw() { lock.withLock { current = false } }
    var didBlockUI: Bool { lock.withLock { usedMainThread } }

    func push(_ ticket: String = first, remaining: Int = 45_000) {
        lock.withLock {
            current = true
            waiting = ["ticket": ticket, "remaining_ms": remaining, "pid": 123,
                       "review": ["command": Self.command, "agent": "codex", "reason": "PRIVATE_REASON", "cwd": "/PRIVATE_DIR"]]
        }
    }

    func sent(_ op: String) -> [[String: Any]] {
        lock.withLock { messages.filter { $0["op"] as? String == op } }
    }

    private func reply(_ data: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "ok": true, "data": data])
    }

    func preparePermissionReview(pane: UInt32) throws -> Data {
        try lock.withLock {
            usedMainThread = usedMainThread || Thread.isMainThread
            guard pane == 1, child != nil else { throw CancellationError() }
            return try reply(["key": Self.key, "attachment": Self.attachment, "instance": instance])
        }
    }

    func openSSHControl() throws -> any SSHReviewTransport {
        guard let child else { throw CancellationError() }
        return child
    }

    func permissionRequest(_ request: [String: Any]) throws -> Data {
        try lock.withLock {
            guard child == nil, !disconnected else { throw CancellationError() }
            usedMainThread = usedMainThread || Thread.isMainThread
            messages.append(request)
            switch request["op"] as? String {
            case "bind": return try reply(["instance": instance, "attachment": attachment])
            case "next":
                defer { waiting = nil }
                if let waiting { return try reply(["request": waiting]) }
                return try reply(["request": NSNull()])
            case "check": return try reply(["current": current])
            case "decide":
                if loseReply { throw AkittyError.core("Lost the decision acknowledgement.") }
                if let decisionReceipt { return try reply(["receipt": decisionReceipt]) }
                return try reply(["receipt": request["allow"] as? Bool == true ? "allow_sent" : "deny_sent"])
            case "receipt": return try reply(["receipt": receipt])
            case "cancel": return try reply([:])
            default: throw CancellationError()
            }
        }
    }
}

extension WorkspaceTests {
    @MainActor private func reviewService(_ app: AkittyApplication) -> AgentRequests {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let service = AgentRequests(source: { app.windows.flatMap(\.panes).map(\.terminal) },
                                    store: AgentEventStore(directory: directory))
        service.cooldownInterval = 0
        return service
    }

    @MainActor private func waitForReview(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw AkittyError.core("Timed out waiting for the SSH permission fixture.")
    }

    @MainActor func testSSHReviewConfirmationHasNoReturnDefaultAndEscapeCancels() {
        _ = NSApplication.shared
        let prompt = AkittyApplication.sshReviewPrompt(target: "tools @ ci.example · Pane 3")
        var step = 0
        let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                step += 1
                guard step <= 40, let window = NSApp.modalWindow, window === prompt.window else {
                    XCTFail("Expected the SSH confirmation to close after Escape")
                    NSApp.abortModal()
                    return
                }
                guard step <= 2 else { return }
                XCTAssertNil(window.defaultButtonCell)
                XCTAssertIdentical(window.initialFirstResponder, prompt.buttons[0])
                XCTAssertEqual(prompt.buttons.map(\.keyEquivalent), ["\u{1b}", ""])
                let key = step == 1 ? "\r" : "\u{1b}"
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: key,
                                             charactersIgnoringModifiers: key, isARepeat: false, keyCode: step == 1 ? 36 : 53)!
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        XCTAssertEqual(prompt.runModal(), .alertFirstButtonReturn)
        XCTAssertGreaterThanOrEqual(step, 2, "Return alone must leave the confirmation open")
    }

    @MainActor func testSSHReviewChecksIdentityAndNeverUsesLocalTransportsOrSavedRules() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        defer { service.stop(); app.windows.forEach { $0.window?.close() } }
        let terminal = try XCTUnwrap(app.windows.last?.active)
        _ = try await waitForScreen(terminal) { !$0.exited }
        XCTAssertNil(terminal.session.sshReviewTransport, "A host label does not turn a local fixture into SSH")
        let local = try WorkspaceConnection(host: nil, helper: helper, environment: env)
        defer { local.disconnect() }
        XCTAssertThrowsError(try local.openSSHControl())
        XCTAssertThrowsError(try local.permissionRequest(["op": "next"]))
        XCTAssertThrowsError(try SSHWorkspaceReview.start(in: terminal, service: service, writer: local))
        for link in [ReviewLink(attachment: ReviewLink.first), ReviewLink(instance: ReviewLink.second), ReviewLink(host: "other")] {
            let writer = ReviewLink(link)
            try SSHWorkspaceReview.start(in: terminal, service: service, writer: writer)
            try await waitForReview { terminal.sshReview == nil }
            XCTAssertTrue(writer.isConnected)
            XCTAssertFalse(link.isConnected)
            XCTAssertTrue(link.sent("next").isEmpty)
        }
        XCTAssertTrue(service.historyRows().isEmpty)
        XCTAssertNil(terminal.session.workspaceApproval)
        let label = try XCTUnwrap(terminal.session.workspaceLabel)
        let prompt = AkittyApplication.sshReviewPrompt(target: label)
        XCTAssertEqual(prompt.buttons.map(\.title), ["Cancel", "Review This Pane"])
        XCTAssertTrue(AkittyApplication.sshReviewTitle.contains("Preview"))
        XCTAssertTrue(prompt.messageText.contains("Preview"))
        XCTAssertIdentical(prompt.window.initialFirstResponder, prompt.buttons[0])
        XCTAssertTrue(prompt.messageText.contains("native @ dev@build.example · Pane 1"))
        let alert = AgentRequests.decisionAlert(.init(agent: "codex", tool: "Bash", command: "pwd", cwd: "/", reason: nil),
                                                target: .sshWorkspace(label), offerAlwaysAllow: true)
        XCTAssertEqual(alert.buttons.map(\.title), ["Allow Once", "Deny"])
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\r")
        XCTAssertTrue(alert.informativeText.contains("SSH workspace " + label))
        XCTAssertTrue(alert.informativeText.contains("Preview"))
        XCTAssertFalse(alert.informativeText.contains("on this Mac"))
    }

    @MainActor func testSSHReviewUsesHumanSheetAndDoesNotExposeRemoteAuthorityToShortcutsOrIPC() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        let previous = NSApp.delegate
        NSApp.delegate = app
        defer { service.stop(); app.windows.forEach { $0.window?.close() }; NSApp.delegate = previous }
        let terminal = try XCTUnwrap(app.windows.last?.active)
        let window = try XCTUnwrap(terminal.window)
        _ = try await waitForScreen(terminal) { !$0.exited }
        let link = ReviewLink(), writer = ReviewLink(link)
        XCTAssertNil(terminal.sshReview)
        try SSHWorkspaceReview.start(in: terminal, service: service, writer: writer)
        for (ticket, allow) in [(ReviewLink.first, false), (ReviewLink.second, true)] {
            link.push(ticket)
            try await waitForReview { window.attachedSheet != nil && service.pendingApprovalCount == 1 }
            let confirmation = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(confirmation.defaultButtonCell?.title, "Deny")
            XCTAssertEqual((confirmation.initialFirstResponder as? NSButton)?.title, "Deny")
            let row = try XCTUnwrap(service.historyRows().first)
            XCTAssertEqual(row.kind, "SSH permission")
            XCTAssertTrue(row.canShow)
            XCTAssertTrue(service.showApproval(for: row.key))
            XCTAssertNil(service.status(of: row.key.id))
            XCTAssertFalse(terminal.session.acceptsLocalAgentRequests)
            XCTAssertFalse(service.enabled)
            XCTAssertTrue(try app.terminalEntities().isEmpty)
            let listed = try await ListWorkspacePanesIntent().perform()
            let summary = try XCTUnwrap(listed.value?.first?.summary)
            XCTAssertFalse(summary.contains("PRIVATE"))
            XCTAssertFalse(summary.contains(ReviewLink.host))
            let permission = try XCTUnwrap(terminal.sshReview?.current)
            var wrong = AgentRequests.PermissionRequest(agent: "codex", tool: "Bash",
                command: "printf 'PRIVATE-e\u{301}'", cwd: "/PRIVATE_DIR", reason: "PRIVATE_REASON")
            XCTAssertEqual(wrong.command, permission.request.command)
            XCTAssertFalse(permission.matches(wrong), "Canonically equivalent bytes are different requests")
            wrong.canRemember = true
            XCTAssertFalse(permission.matches(wrong))
            do {
                _ = try await service.request("pwd", in: terminal, origin: .ssh(permission))
                XCTFail("A permission hook cannot send terminal input")
            } catch {}
            XCTAssertIdentical(window.attachedSheet, confirmation)
            if allow {
                window.endSheet(confirmation, returnCode: .alertFirstButtonReturn)
            } else {
                let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: confirmation.windowNumber, context: nil,
                                                         characters: "\r", charactersIgnoringModifiers: "\r",
                                                         isARepeat: false, keyCode: 36))
                if !confirmation.performKeyEquivalent(with: key) { confirmation.sendEvent(key) }
            }
            try await waitForReview { !service.hasActiveRequest && window.attachedSheet == nil }
            let answered = try XCTUnwrap(service.historyRows().first { $0.key == row.key })
            XCTAssertEqual(answered.phase, allow ? .allowed : .denied)
            XCTAssertFalse(answered.canCheck)
            XCTAssertFalse(permission.valid)
            let sent = try XCTUnwrap(link.sent("decide").last)
            XCTAssertEqual(Set(sent.keys), ["op", "ticket", "allow"])
            XCTAssertEqual(sent["ticket"] as? String, ticket)
            XCTAssertEqual(sent["allow"] as? Bool, allow)
        }
        XCTAssertEqual(link.sent("decide").count, 2)
        let bind = try XCTUnwrap(link.sent("bind").first)
        XCTAssertEqual(Set(bind.keys), ["op", "name", "pane", "key"])
        XCTAssertEqual(bind["key"] as? String, ReviewLink.key)
        XCTAssertFalse(link.didBlockUI || writer.didBlockUI)
        let log = String(decoding: try service.store.export(), as: UTF8.self)
        for label in ["ssh_permission", "ssh_permission_chosen", "allowed", "denied", "ssh_permission_sent"] {
            XCTAssertTrue(log.contains(label))
        }
        for privateText in ["PRIVATE", ReviewLink.host, ReviewLink.key, ReviewLink.first, ReviewLink.instance] {
            XCTAssertFalse(log.contains(privateText))
        }
        XCTAssertFalse(terminal.snapshot?.text.contains("PRIVATE") == true)
        XCTAssertNil(terminal.snapshot?.control)
    }
}

extension WorkspaceTests {
    @MainActor func testSSHReviewWithdrawsOnReclaimOrRemoteCancellationAndDoesNotLeakToAnotherAttachment() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        defer { service.stop(); app.windows.forEach { $0.window?.close() } }
        let terminal = try XCTUnwrap(app.windows.last?.active)
        let target = try XCTUnwrap(terminal.session.workspace), window = try XCTUnwrap(terminal.window)
        _ = try await waitForScreen(terminal) { !$0.exited }
        let link = ReviewLink(), writer = ReviewLink(link)
        try SSHWorkspaceReview.start(in: terminal, service: service, writer: writer)
        link.push()
        try await waitForReview { window.attachedSheet != nil }
        let stale = try XCTUnwrap(service.historyRows().first?.key)
        link.withdraw()
        try await waitForReview { !service.hasActiveRequest && window.attachedSheet == nil }
        XCTAssertEqual(service.historyRows().first?.phase, .cancelled)
        XCTAssertFalse(service.showApproval(for: stale))
        XCTAssertTrue(link.isConnected)
        XCTAssertTrue(link.sent("decide").isEmpty)
        link.push(ReviewLink.second)
        try await waitForReview { window.attachedSheet != nil }
        terminal.reclaimAgentControl(nil)
        XCTAssertNil(terminal.sshReview)
        XCTAssertFalse(link.isConnected)
        XCTAssertTrue(writer.isConnected)
        try await waitForReview { !service.hasActiveRequest && window.attachedSheet == nil }
        XCTAssertTrue(link.sent("decide").isEmpty)
        XCTAssertEqual(service.historyRows().first?.phase, .cancelled)
        terminal.send("printf '\\n%s%s\\n' STILL _LIVE\r")
        _ = try await waitForScreen(terminal) { $0.lines.contains { $0.hasPrefix("STILL_LIVE") } }
        let last = ReviewLink()
        try SSHWorkspaceReview.start(in: terminal, service: service, writer: ReviewLink(last))
        last.push()
        try await waitForReview { window.attachedSheet != nil }
        window.close()
        try await waitForReview { !service.hasActiveRequest && !last.isConnected }
        XCTAssertTrue(last.sent("decide").isEmpty)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertNil(restored.active?.sshReview)
        XCTAssertFalse(restored.active?.session.acceptsLocalAgentRequests == true)
        XCTAssertEqual(service.pendingApprovalCount, 0)
    }

    @MainActor func testSSHReviewLostAcknowledgementUsesMatchingReceiptWithoutRepeatingTheAnswer() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        service.archive.start(); service.archive.flush()
        service.archive.setSaving(true); service.archive.flush()
        defer { service.stop(); app.windows.forEach { $0.window?.close() } }
        let original = try XCTUnwrap(app.windows.last?.active)
        let target = try XCTUnwrap(original.session.workspace)
        let window = try XCTUnwrap(original.window)
        _ = try await waitForScreen(original) { !$0.exited }
        let lost = ReviewLink(loseReply: true)
        try SSHWorkspaceReview.start(in: original, service: service, writer: ReviewLink(lost))
        lost.push()
        try await waitForReview { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForReview { original.sshReview == nil && !service.hasActiveRequest }
        let initial = try XCTUnwrap(service.historyRows().first)
        XCTAssertEqual(initial.phase, .unknown)
        XCTAssertEqual(service.archive.saved.map(\.outcome), [.unknown])
        XCTAssertFalse(initial.canCheck)
        XCTAssertTrue(initial.detail.contains("SSH"))
        XCTAssertEqual(lost.sent("decide").count, 1)
        window.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let pane = try XCTUnwrap(restored.active)
        XCTAssertNil(pane.sshReview)
        XCTAssertNotEqual(pane.session.id, original.session.id)
        let wrongInstance = ReviewLink(instance: ReviewLink.second, receipt: "allow_sent")
        try SSHWorkspaceReview.start(in: pane, service: service, writer: ReviewLink(wrongInstance, instance: ReviewLink.second))
        try await waitForReview { pane.sshReview?.connected == true }
        XCTAssertFalse(service.historyRows().first?.canCheck == true)
        let wrongResult = await service.checkWorkspaceReceipt(for: initial.key)
        XCTAssertFalse(wrongResult)
        XCTAssertTrue(wrongInstance.sent("receipt").isEmpty)
        pane.sshReview?.stop()
        for receipt in ["unknown", "deny_sent", "allow_sent"] {
            let link = ReviewLink(receipt: receipt)
            try SSHWorkspaceReview.start(in: pane, service: service, writer: ReviewLink(link))
            try await waitForReview { service.historyRows().first?.canCheck == true }
            let confirmed = await service.checkWorkspaceReceipt(for: initial.key)
            XCTAssertEqual(confirmed, receipt == "allow_sent")
            XCTAssertTrue(link.sent("decide").isEmpty)
            XCTAssertEqual(link.sent("receipt").first?["ticket"] as? String, ReviewLink.first)
            pane.sshReview?.stop()
        }
        let verified = try XCTUnwrap(service.historyRows().first)
        XCTAssertEqual(verified.phase, .answerSent)
        service.archive.flush()
        XCTAssertEqual(service.archive.saved.map(\.outcome), [.answerSent])
        let saved = try XCTUnwrap(service.archive.saved.first)
        XCTAssertEqual(saved.target, .ssh)
        XCTAssertEqual(saved.answer, .allowed)
        let data = try XCTUnwrap(service.store.readRequestSummaries())
        let text = String(decoding: data, as: UTF8.self)
        for privateValue in [ReviewLink.host, ReviewLink.first, ReviewLink.key, ReviewLink.instance, "PRIVATE"] {
            XCTAssertFalse(text.contains(privateValue))
        }
        XCTAssertTrue(verified.initiallyUnknown)
        XCTAssertFalse(verified.needsCheck)
        XCTAssertFalse(verified.canCheck)
        XCTAssertEqual(lost.sent("decide").count, 1)
    }

    @MainActor func testSSHReviewWithdrawsAnExpiringRequestAndStopsWithTheApplication() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        defer { service.stop(); app.windows.forEach { $0.window?.close() } }
        let pane = try XCTUnwrap(app.windows.last?.active)
        _ = try await waitForScreen(pane) { !$0.exited }
        let link = ReviewLink(), writer = ReviewLink(link)
        try SSHWorkspaceReview.start(in: pane, service: service, writer: writer)
        link.push(remaining: 5_000)
        try await waitForReview { link.sent("cancel").count == 1 }
        XCTAssertNil(pane.window?.attachedSheet)
        XCTAssertEqual(service.historyRows().first?.phase, .expired)
        XCTAssertTrue(link.sent("decide").isEmpty)
        link.push(ReviewLink.second)
        try await waitForReview { pane.window?.attachedSheet != nil }
        service.stop()
        try await waitForReview { !service.hasActiveRequest && pane.window?.attachedSheet == nil }
        XCTAssertNil(pane.sshReview)
        XCTAssertTrue(writer.isConnected)
        XCTAssertFalse(link.isConnected)
        XCTAssertTrue(link.sent("decide").isEmpty)
    }

    @MainActor func testSSHReviewRejectsInvalidEvents() throws {
        func event(ticket: String = ReviewLink.first, pid: Int32 = 1, remaining: Int = 45_000,
                   agent: String = "codex", command: String = "pwd", cwd: String = "/tmp", reason: String? = nil) -> SSHReviewEvent {
            .init(ticket: ticket, pid: pid, remaining_ms: remaining, review: .init(agent: agent, command: command, cwd: cwd, reason: reason))
        }
        XCTAssertEqual(try event(agent: "claude-code").validated().command, "pwd")
        for invalid in [event(ticket: "not-an-id"), event(pid: 0), event(remaining: 0), event(remaining: 45_001),
                        event(agent: "other"), event(command: "x\u{2060}y"), event(command: "foo\rbar"),
                        event(command: String(repeating: "a", count: 4097)), event(cwd: "relative"),
                        event(reason: String(repeating: "a", count: 1025))] {
            XCTAssertThrowsError(try invalid.validated())
        }
    }
}

extension WorkspaceTests {
    @MainActor func testSSHReviewKeepsAHealthyChannelAfterWithdrawalAndShowsOnlyConfirmedDelivery() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true, displayHost: ReviewLink.host)
        let service = reviewService(app)
        defer { service.stop(); app.windows.forEach { $0.window?.close() } }
        let pane = try XCTUnwrap(app.windows.last?.active), window = try XCTUnwrap(pane.window)
        _ = try await waitForScreen(pane) { !$0.exited }
        let overview = AgentOverviewController(source: { app.windows }) { _, _ in }
        defer { overview.close() }
        for receipt in ["cancelled", "unknown"] {
            let link = ReviewLink(receipt: "cancelled", decisionReceipt: receipt)
            try SSHWorkspaceReview.start(in: pane, service: service, writer: ReviewLink(link))
            link.push()
            try await waitForReview { window.attachedSheet != nil }
            let key = try XCTUnwrap(service.historyRows().first?.key)
            window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
            try await waitForReview { !service.hasActiveRequest && window.attachedSheet == nil }
            XCTAssertTrue(pane.sshReview?.connected == true)
            XCTAssertEqual(link.sent("decide").count, 1)
            let row = try XCTUnwrap(service.historyRows().first { $0.key == key })
            XCTAssertEqual(row.decision, "Human · Allow")
            XCTAssertEqual(row.phase, receipt == "cancelled" ? .cancelled : .unknown)
            if receipt == "unknown" {
                XCTAssertTrue(row.canCheck)
                let checked = await service.checkWorkspaceReceipt(for: key)
                XCTAssertTrue(checked)
                XCTAssertEqual(service.historyRows().first { $0.key == key }?.phase, .withdrawn)
            }
            overview.refresh()
            overview.select(sessionID: pane.session.id)
            XCTAssertEqual(overview.entries.first?.row.executionEntry, "SSH permission review (Preview)")
            XCTAssertEqual(overview.entries.first?.row.controller, "Human")
            XCTAssertEqual(overview.reclaimButton.title, "Stop SSH Review")
            XCTAssertTrue(overview.reclaimButton.isEnabled)
            overview.reclaimSelected(nil)
            XCTAssertNil(pane.sshReview)
            XCTAssertTrue(link.sent("cancel").isEmpty)
            XCTAssertEqual(overview.entries.first?.row.executionEntry, "Observation only")
        }
        let log = String(decoding: try service.store.export(), as: UTF8.self)
        XCTAssertTrue(log.contains("ssh_permission_chosen"))
        XCTAssertTrue(log.contains("ssh_permission_unconfirmed"))
        XCTAssertFalse(log.contains("ssh_permission_sent"))
    }
}
