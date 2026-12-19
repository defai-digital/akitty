import AppKit
import ApplicationServices
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testLegacyPaneCanAnnounceVisibleChangesWithoutReadingErrorTextAloud() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
        defer { connection.disconnect() }
        _ = try await Task.detached {
            try connection.payload(["op": "create", "name": "legacy", "shell": "/bin/sh"])
        }.value
        let session = TerminalSession(workspace: .init(host: nil, name: "legacy"), connection: connection)
        let app = AkittyApplication()
        let owner = try app.mountWorkspace(WorkspaceOpening(single: session))
        defer { owner.window?.close() }
        let view = try XCTUnwrap(owner.active)
        let snapshot = try await waitForScreen(view) { _ in true }
        let report = "Program reports an error."
        XCTAssertEqual(view.announcementInKeyWindow(report), "Pane 1. \(report)")
        view.isHidden = true
        XCTAssertNil(view.announcementInKeyWindow(report))
        view.isHidden = false
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        record["error"] = "UNVERIFIED_TEXT"
        view.applySnapshot(.success(try JSONDecoder().decode(Snapshot.self, from: JSONSerialization.data(withJSONObject: record))))
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace legacy, Terminal error")
        XCTAssertEqual(view.accessibilityHelp(), "Terminal error. Check the pane status before sending input.")
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testSystemAccessibilityReadsOnlyVisibleWorkspacePanes() async throws {
        guard AXIsProcessTrusted() else { throw XCTSkip("Needs Accessibility permission for the app running the tests.") }
        let previous = NSApplication.shared.activationPolicy()
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
        defer { NSApplication.shared.setActivationPolicy(previous) }
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "native"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        let owner = try app.showWorkspaceTerminal(group)
        let host = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 1)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        owner.perform(.previousPane)
        owner.splitWorkspaceBelow()
        try await waitForLayout(owner, count: 3)
        owner.perform(.newTab)
        try await waitForLayout(owner, count: 4)
        let fourth = try XCTUnwrap(owner.active)

        func check(_ ids: [UInt32]) throws {
            let focused = try XCTUnwrap(owner.active)
            let expected = ids.map { "Pane \($0), local workspace native" }
            // A same-process AX query can synchronously lay out NSSplitView.
            // Keep it on the main actor, even though it uses the system API.
            host.layoutIfNeeded()
            let tree = try XCTUnwrap(AgentAccessibilityAuditTests.axElements(window: host.title),
                                     AgentAccessibilityAuditTests.missingWindow)
            XCTAssertEqual(tree.filter { $0.role == kAXTextAreaRole }.map(\.label), expected)
            XCTAssertTrue(host.firstResponder === focused, "Reading the tree must not change the input target")
        }
        try check([4])
        owner.perform(.previousTab)
        XCTAssertNil(fourth.announcementInKeyWindow("Terminal shell exited."))
        try check([1, 3, 2])
        let session = try XCTUnwrap(owner.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
