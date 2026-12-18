import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testWorkspaceCreationFormSeparatesMacPathsAndApprovalsFromSSH() throws {
        _ = NSApplication.shared
        let form = AkittyApplication.WorkspaceCreationForm()
        func enterHost(_ host: String) {
            form.host.stringValue = host
            form.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: form.host))
            form.prompt.window.layoutIfNeeded()
        }
        form.prompt.layout()
        form.prompt.window.layoutIfNeeded()
        XCTAssertThrowsError(try form.selection())
        form.name.stringValue = "app"
        XCTAssertNil(try form.selection().directory)
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertTrue(form.choose.isEnabled)
        XCTAssertEqual(form.choose.accessibilityIdentifier(), "workspace-choose-folder")
        XCTAssertNotNil(form.choose.window)
        XCTAssertGreaterThanOrEqual(form.choose.frame.width, form.choose.fittingSize.width)
        XCTAssertTrue(form.remoteFolder.isHidden)
        form.folder.stringValue = "/tmp/專案 ⭐️"
        form.approval.state = .on
        XCTAssertTrue(try form.selection().allowRequests)
        // Even before the change notification, the wrong field is never used.
        form.host.stringValue = "dev"
        XCTAssertThrowsError(try form.selection())
        enterHost("tester@dev")
        XCTAssertFalse(form.choose.isEnabled)
        XCTAssertFalse(form.approval.isEnabled)
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertNil(try form.selection().directory)
        form.remoteFolder.stringValue = "/srv/remote checkout"
        XCTAssertEqual(try form.selection().directory, "/srv/remote checkout")
        XCTAssertFalse(form.remoteFolder.isHidden)
        XCTAssertNotNil(form.remoteFolder.window)
        enterHost("-invalid")
        XCTAssertThrowsError(try form.selection())
        enterHost("")
        XCTAssertTrue(form.choose.isEnabled)
        XCTAssertTrue(form.approval.isEnabled)
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertEqual(try form.selection().directory, "/tmp/專案 ⭐️")
        XCTAssertNotNil(form.choose.window)
        XCTAssertTrue(form.remoteFolder.isHidden)
    }

    func testStartingDirectoriesRequireBoundedAbsolutePathsOnBothHosts() {
        for path in ["", ".", "~/project", "/a\0b", "/a\nb", "/x\u{2028}y", "/x\u{202e}dir",
                     "/" + String(repeating: "a", count: 4096), "/" + String(repeating: "門", count: 1366)] {
            XCTAssertThrowsError(try WorkspaceClient.validateStartingPath(path))
        }
        for path in ["/", "/project 🧑‍💻", "/a b/專案", "/" + String(repeating: "門", count: 1365)] {
            XCTAssertNoThrow(try WorkspaceClient.validateStartingPath(path))
        }
    }

    @MainActor func testStartingFolderPreflightAndThreeShellsInTheOriginalProject() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let client = WorkspaceClient(helper: helper, environment: env)
        let root = URL(fileURLWithPath: try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"]))
        let project = root.appendingPathComponent("專案 1")
        let alias = root.appendingPathComponent("我的 project")
        let marker = project.appendingPathComponent("workspace-project-marker")
        let fm = FileManager.default
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        try Data().write(to: marker)
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let target = WorkspaceTarget(host: nil, name: "project")
        func start(_ path: String) async throws -> WorkspaceOpening {
            var settings = TerminalPreferences()
            settings.shell = "/bin/sh"
            return try await client.open(target, create: true, directory: path, instance: nil,
                                         allowRequests: false, preferences: settings)
        }
        func refuse(_ url: URL, _ message: String) async throws {
            do {
                let opening = try await start(url.path)
                opening.discard()
                XCTFail("Unexpected workspace creation")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
            }
        }
        try fm.removeItem(at: alias)
        try await refuse(alias, "unavailable")
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        try await refuse(marker, "file")
        try await refuse(root.appendingPathComponent("unmounted"), "unavailable")
        if getuid() != 0 {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: project.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: project.path) }
            try await refuse(alias, "permission")
        }
        let entries = try await client.list(host: nil)
        XCTAssertEqual(entries.map(\.name), ["native"])
        let window = try app.showWorkspaceTerminal(try await start(alias.path))
        try await waitForLayout(window, count: 1)
        for index in 0..<3 {
            if index > 0 {
                window.perform(index == 1 ? .split : .newTab)
                try await waitForLayout(window, count: index + 1)
            }
            let pane = try XCTUnwrap(window.active)
            pane.send("test -f workspace-project-marker && printf '\\n%s%s\\n' PROJECT _FOUND; cd /\r")
            _ = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("PROJECT_FOUND") } }
        }
        XCTAssertEqual(window.workspaceLayout()?.tabs.map { $0.panes.count }, [2, 1])
        XCTAssertTrue(window.panes.allSatisfy { !$0.terminal.session.workspaceDisconnected })
    }
}
