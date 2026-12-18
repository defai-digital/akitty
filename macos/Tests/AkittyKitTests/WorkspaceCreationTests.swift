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
        func checkVisible(_ control: NSView) throws {
            let stack = try XCTUnwrap(form.prompt.accessoryView)
            XCTAssertFalse(control.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(control.isDescendant(of: stack))
            XCTAssertTrue(stack.bounds.insetBy(dx: -1, dy: -1).contains(control.convert(control.bounds, to: stack)))
        }
        form.prompt.layout()
        form.prompt.window.layoutIfNeeded()
        func names() -> [String] {
            AgentAccessibilityAuditTests.elements(of: form.prompt.window)
                .filter { $0.role == NSAccessibility.Role.textField.rawValue }.map(\.label)
        }
        XCTAssertEqual(names(), ["Workspace name", "SSH host (blank for this Mac)", "Starting folder (optional)"])
        XCTAssertThrowsError(try form.selection())
        form.name.stringValue = "app"
        XCTAssertNil(try form.selection().directory)
        XCTAssertNil(try form.selection().starter)
        let layouts: [(WorkspaceStarter?, Bool)] = [(nil, false), (.three, false), (.five, false), (.three, true), (.five, true)]
        XCTAssertEqual(form.layout.numberOfItems, layouts.count)
        XCTAssertEqual(form.layout.accessibilityLabel(), "Starting layout")
        try checkVisible(form.layout)
        XCTAssertGreaterThanOrEqual(form.layout.frame.width, form.layout.fittingSize.width)
        for (index, expected) in layouts.enumerated() {
            form.approval.state = .on
            form.layout.selectItem(at: index)
            XCTAssertTrue(form.layout.sendAction(form.layout.action, to: form.layout.target))
            let selection = try form.selection()
            XCTAssertEqual(selection.starter, expected.0)
            XCTAssertEqual(selection.labelPanes, expected.1)
            XCTAssertFalse(selection.allowRequests)
            if expected.1 {
                let title = try XCTUnwrap(form.layout.titleOfSelectedItem)
                XCTAssertTrue(title.contains("Labels") && title.contains("Tests") && title.contains("Logs"))
                XCTAssertTrue(form.layout.accessibilityHelp()?.contains("No commands") == true)
                try checkVisible(form.layout)
            }
        }
        form.host.stringValue = "dev"
        XCTAssertThrowsError(try form.selection())
        form.host.stringValue = ""
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertTrue(form.choose.isEnabled)
        XCTAssertEqual(form.choose.accessibilityIdentifier(), "workspace-choose-folder")
        try checkVisible(form.choose)
        try checkVisible(form.folder)
        XCTAssertGreaterThanOrEqual(form.choose.frame.width, form.choose.fittingSize.width)
        XCTAssertTrue(form.remoteFolder.isHidden)
        form.folder.stringValue = "/tmp/專案 ⭐️"
        form.approval.state = .on
        XCTAssertTrue(try form.selection().allowRequests)
        // Even before the change notification, the wrong field is never used.
        form.host.stringValue = "dev"
        XCTAssertThrowsError(try form.selection())
        enterHost("tester@dev")
        XCTAssertEqual(names(), ["Workspace name", "SSH host (blank for this Mac)", "Remote starting directory (optional)"])
        XCTAssertFalse(form.choose.isEnabled)
        XCTAssertFalse(form.layout.isEnabled)
        XCTAssertNil(try form.selection().starter)
        XCTAssertFalse(try form.selection().labelPanes)
        XCTAssertFalse(form.approval.isEnabled)
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertNil(try form.selection().directory)
        form.remoteFolder.stringValue = "/srv/remote checkout"
        XCTAssertEqual(try form.selection().directory, "/srv/remote checkout")
        XCTAssertFalse(form.remoteFolder.isHidden)
        try checkVisible(form.remoteFolder)
        XCTAssertTrue(form.choose.window == nil || form.choose.isHiddenOrHasHiddenAncestor)
        enterHost("-invalid")
        XCTAssertThrowsError(try form.selection())
        enterHost("")
        XCTAssertTrue(form.choose.isEnabled)
        XCTAssertTrue(form.layout.isEnabled)
        XCTAssertNil(try form.selection().starter)
        XCTAssertTrue(form.approval.isEnabled)
        XCTAssertFalse(try form.selection().allowRequests)
        XCTAssertEqual(try form.selection().directory, "/tmp/專案 ⭐️")
        try checkVisible(form.choose)
        try checkVisible(form.folder)
        XCTAssertTrue(form.remoteFolder.isHidden)
    }

    @MainActor func testFailedFolderCheckKeepsTheDraftAndWaitsForAnotherChoice() async throws {
        _ = NSApplication.shared
        // Even a missing executable must not obscure a preflight error.
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AkittyApplication(workspaceClient: WorkspaceClient(helper: missing))
        let form = AkittyApplication.WorkspaceCreationForm()
        form.name.stringValue = "mac-draft"
        form.folder.stringValue = missing.path
        form.layout.selectItem(at: 2)
        form.approval.state = .on
        var visits = 0
        let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                guard window === form.prompt.window else {
                    XCTFail("Validation should return to the creation dialog")
                    NSApp.abortModal()
                    return
                }
                visits += 1
                if visits == 1 {
                    NSApp.stopModal(withCode: .alertFirstButtonReturn)
                } else {
                    XCTAssertTrue(form.prompt.informativeText.contains("unavailable"))
                    XCTAssertEqual(form.name.stringValue, "mac-draft")
                    XCTAssertEqual(form.folder.stringValue, missing.path)
                    XCTAssertEqual(form.layout.indexOfSelectedItem, 2)
                    XCTAssertEqual(form.approval.state, .on)
                    NSApp.stopModal(withCode: .alertSecondButtonReturn)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        await app.createWorkspace(using: form)
        XCTAssertEqual(visits, 2)
        XCTAssertFalse(app.choosingWorkspace)
        XCTAssertTrue(app.windows.isEmpty)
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
            try await refuse(marker, "permission")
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
