import AppKit
import ApplicationServices
import XCTest
@testable import AkittyKit

final class WorkspaceAccessibilityTests: XCTestCase {
    private typealias Audit = AgentAccessibilityAuditTests

    // Same-process AX queries can invoke AppKit directly on the calling thread.
    @MainActor private func readWindow(_ window: NSWindow, showing text: String) async throws -> [Audit.Element] {
        let title = window.title
        var tree: [Audit.Element]?
        for _ in 0..<40 {
            tree = Audit.axElements(window: title)
            if let tree, Audit.spoken(tree).contains(text) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let rows = try XCTUnwrap(tree, Audit.missingWindow)
        XCTAssertTrue(Audit.spoken(rows).contains(text), Audit.spoken(rows))
        Audit.assertEveryControlIsNamed(rows)
        return rows
    }

    @discardableResult
    private func control(_ rows: [Audit.Element], _ label: String, role: String = kAXButtonRole,
                         enabled: Bool = true, file: StaticString = #filePath, line: UInt = #line) throws -> Audit.Element {
        let matches = rows.filter { $0.role == role && $0.label == label }
        XCTAssertEqual(matches.count, 1, "Expected \(label) in \(Audit.spoken(rows))", file: file, line: line)
        let item = try XCTUnwrap(matches.first, file: file, line: line)
        XCTAssertEqual(item.enabled, enabled, label, file: file, line: line)
        if enabled { XCTAssertEqual(item.canPress, true, label, file: file, line: line) }
        return item
    }

    @MainActor private func checkOverview() async throws {
        let overview = AgentOverviewController(source: { [] }, localWorkspaces: { _ in
            XCTFail("Reading the tree must not attach a workspace")
        }) { _, _ in XCTFail("No terminal selected") }
        defer { overview.close() }
        let window = try XCTUnwrap(overview.window)
        window.title = "Agent Overview \(UUID())"
        window.orderFront(nil)
        let rows = try await readWindow(window, showing: "Local Workspaces…")
        let workspaces = try control(rows, "Local Workspaces…")
        XCTAssertTrue(workspaces.help.contains("on this Mac"), workspaces.help)
        try control(rows, "Attention filter", role: kAXPopUpButtonRole)
        try control(rows, "Request History…")
        try control(rows, "Reclaim Control", enabled: false)
    }

    @MainActor private func checkPicker() async throws {
        let entries = try WorkspaceCatalog.fixture([
            ["name": "busy", "attached": true, "exited": false, "pane_count": 1, "workspace_id": String(repeating: "a", count: 64)],
            ["name": "done", "attached": false, "exited": true, "pane_count": 2, "workspace_id": String(repeating: "b", count: 64)],
            ["name": "work", "attached": false, "exited": false, "pane_count": 3,
             "workspace_id": String(repeating: "c", count: 64), "approval_instance": String(repeating: "d", count: 64)],
        ])
        let form = try AkittyApplication.WorkspaceAttachmentForm(entries, host: nil, source: .localOverview)
        form.prompt.layout()
        let window = form.prompt.window
        window.title = "Workspace picker \(UUID())"
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let initial = try await readWindow(window, showing: "Choose a workspace.")
        let placeholder = try control(initial, "Workspace", role: kAXPopUpButtonRole)
        XCTAssertTrue(placeholder.help.contains("Unavailable workspaces cannot be attached."), placeholder.help)
        try control(initial, "Attach", enabled: false)
        try control(initial, "Review local agent requests while attached", role: kAXCheckBoxRole, enabled: false)
        for (index, value, reason) in [(2, "work · 3 panes", "Attach to view"), (0, "Attached elsewhere", "Already attached"),
                                       (1, "done · 2 panes · Exited", "All shells exited")] {
            XCTAssertTrue(form.picker.selectItem(withTag: index))
            XCTAssertTrue(form.picker.sendAction(form.picker.action, to: form.picker.target))
            let rows = try await readWindow(window, showing: reason)
            let popup = try control(rows, "Workspace", role: kAXPopUpButtonRole)
            XCTAssertTrue(popup.value.contains(value), popup.value)
            XCTAssertTrue(popup.help.contains(reason), popup.help)
            try control(rows, "Attach", enabled: index != 0)
            try control(rows, "Cancel")
            let check = try control(rows, "Review local agent requests while attached", role: kAXCheckBoxRole, enabled: index == 2)
            XCTAssertEqual(check.value, "0")
            if index == 2 {
                form.approval.performClick(nil)
                let optedIn = try await readWindow(window, showing: reason)
                let changed = try control(optedIn, "Review local agent requests while attached", role: kAXCheckBoxRole)
                XCTAssertEqual(changed.value, "1")
            }
        }
    }

    @MainActor private func checkBar() async throws {
        let app = AkittyApplication()
        let owner = try TerminalWindow(app: app, headless: true, createInitialTab: false)
        defer { owner.window?.close() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "Workspace status \(UUID())"
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let bar = WorkspaceBar(owner: owner)
        let view = try XCTUnwrap(window.contentView)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                                     bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     bar.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        let target = WorkspaceTarget(host: "build@lab.example", name: "demo")
        bar.update(target: target, pane: 2, paneLimit: 5, count: 3, state: .stale, exit: nil, waiting: 1, editing: false, note: "Tests")
        window.orderFront(nil)
        let rows = try await readWindow(window, showing: "Stale screen")
        let spoken = Audit.spoken(rows)
        XCTAssertTrue(spoken.contains("Pane 2, SSH workspace demo on build@lab.example, 3 of 5 panes, label: Tests"), spoken)
        XCTAssertTrue(rows.contains { $0.role == kAXStaticTextRole && $0.value.contains("Stale screen") &&
                                      $0.help == WorkspaceDisplayState.delayedInput }, spoken)
        try control(rows, "Show 1 pending request for \(target.title) in Agent Overview")
        try control(rows, "Detach workspace \(target.title)")
        try control(rows, "End workspace \(target.title)")
        // A count from the previous connection must no longer look actionable.
        bar.update(target: target, pane: 3, count: 3, state: .disconnected, exit: nil, waiting: 1, editing: false, hasScreen: true)
        let lost = try await readWindow(window, showing: "Disconnected")
        XCTAssertTrue(Audit.spoken(lost).contains("Pane 3, SSH workspace demo on build@lab.example, 3 of 8 panes"))
        XCTAssertFalse(lost.contains { $0.help == WorkspaceDisplayState.delayedInput || $0.help.contains("Stale screen") })
        try control(lost, "Close last screen of \(target.title)")
        try control(lost, "View last screen of \(target.title), pane 3, as text")
        try control(lost, "Choose a workspace to attach")
        XCTAssertFalse(Audit.spoken(lost).contains("End workspace"))
        XCTAssertFalse(Audit.spoken(lost).contains("Detach workspace"))
        XCTAssertFalse(Audit.spoken(lost).contains("pending request"))
        XCTAssertFalse(Audit.spoken(lost).contains("label: Tests"))
        bar.update(target: target, pane: 1, count: 3, state: .disconnected, exit: nil, waiting: 0, editing: false)
        let blank = try await readWindow(window, showing: "Disconnected · No screen")
        try control(blank, "Close disconnected window for \(target.title)")
        let text = try control(blank, "No screen for \(target.title), pane 1", enabled: false)
        XCTAssertFalse(Audit.spoken(blank).contains("last screen"))
        XCTAssertTrue(text.help.contains("No screen"), text.help)
    }

    @MainActor private func checkDecision(ssh: Bool) async throws {
        let request = AgentRequests.PermissionRequest(agent: "codex", tool: "Bash", command: "echo one\necho 二",
                                                      cwd: "/tmp/demo", reason: "read back")
        let target = WorkspaceTarget(host: ssh ? "lab.example" : nil, name: "demo")
        let name = "\(target.title) · Pane 3"
        let alert = AgentRequests.decisionAlert(request, target: ssh ? .sshWorkspace(name) : .localWorkspace(name), offerAlwaysAllow: true)
        alert.layout()
        let window = alert.window
        window.title = "Workspace review \(UUID())"
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        let rows = try await readWindow(window, showing: request.command)
        let spoken = Audit.spoken(rows)
        XCTAssertTrue(spoken.contains(ssh ? "SSH workspace \(name)" : "Local workspace \(name) on this Mac"), spoken)
        XCTAssertEqual(spoken.contains("Preview"), ssh, spoken)
        XCTAssertTrue(spoken.contains("Allow Codex to run this Bash command?"), spoken)
        XCTAssertTrue(rows.contains { $0.role == kAXTextAreaRole && $0.label == "Complete exact command" &&
                                      $0.value == request.command }, spoken)
        XCTAssertTrue(spoken.contains("Directory reported by Codex: /tmp/demo"), spoken)
        XCTAssertTrue(spoken.contains("Reason given by Codex: read back"), spoken)
        XCTAssertTrue(spoken.contains("only returns your answer"), spoken)
        XCTAssertTrue(spoken.contains(ssh ? "are unverified" : "are not verified"), spoken)
        let allow = try control(rows, "Allow Once")
        let deny = try control(rows, "Deny")
        XCTAssertTrue(allow.help.contains("once"))
        XCTAssertTrue(deny.help.contains("deny"))
        XCTAssertEqual(allow.isDefault, false)
        XCTAssertEqual(deny.isDefault, true)
        XCTAssertFalse(spoken.contains("Always Allow"), spoken)
        XCTAssertEqual(window.defaultButtonCell?.title, "Deny")
    }

    @MainActor func testSystemAccessibilityForWorkspaceSelectionStatusAndReview() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Needs Accessibility permission for the app running the tests.") }
        let previous = NSApplication.shared.activationPolicy()
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        defer { NSApplication.shared.setActivationPolicy(previous) }
        try await checkOverview()
        try await checkPicker()
        try await checkBar()
        try await checkDecision(ssh: false)
        try await checkDecision(ssh: true)
    }
}
