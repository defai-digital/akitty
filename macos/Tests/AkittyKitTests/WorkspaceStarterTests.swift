import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    private enum ExpectedDialog { case none, layout, review, interrupted, labelLimit }

    /// A real modal alert in the test application. Fail a surprise alert
    /// immediately so a missing helper cannot stall the suite.
    @MainActor private func submit(_ form: AkittyApplication.WorkspaceCreationForm, to app: AkittyApplication,
                                   then expected: ExpectedDialog = .none) async {
        var visits = 0, responding = false
        let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !responding, let window = NSApp.modalWindow else { return }
                responding = true
                defer { responding = false }
                visits += 1
                if window.identifier?.rawValue == "workspace-creation-interrupted" {
                    XCTAssertEqual(expected, .interrupted)
                    let labels = AgentAccessibilityAuditTests.elements(of: window).map { $0.label + " " + $0.value }
                    XCTAssertTrue(labels.contains { $0.contains("Attach Workspace") })
                    NSApp.stopModal(withCode: .alertFirstButtonReturn)
                    return
                }
                guard window === form.prompt.window else {
                    XCTFail("Unexpected error opening the workspace.")
                    NSApp.abortModal()
                    return
                }
                if visits == 1 {
                    let index = form.layout.indexOfSelectedItem
                    form.layout.selectItem(at: index)
                    XCTAssertTrue(form.layout.sendAction(form.layout.action, to: form.layout.target))
                    if expected == .review { form.approval.state = .on }
                    form.prompt.buttons[0].performClick(nil)
                } else {
                    let control: NSView = expected == .review ? form.approval : form.layout
                    let message = expected == .labelLimit ? "free temporary labels" : expected == .review ? "local reviews" : "Choose 1 shell"
                    XCTAssertTrue(form.prompt.informativeText.contains(message))
                    XCTAssertFalse(form.prompt.informativeText.contains("startup files"))
                    XCTAssertTrue(window.initialFirstResponder === control)
                    if control.acceptsFirstResponder { XCTAssertTrue(window.firstResponder === control) }
                    XCTAssertEqual(form.approval.state, expected == .review ? .on : .off)
                    XCTAssertEqual(form.layout.indexOfSelectedItem, expected == .labelLimit ? 4 : 2)
                    XCTAssertEqual(form.name.stringValue, "project")
                    XCTAssertEqual(form.folder.stringValue, "/tmp")
                    form.prompt.buttons[1].performClick(nil)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        await app.createWorkspace(using: form)
        XCTAssertEqual(visits, expected == .none ? 1 : 2)
        XCTAssertFalse(app.choosingWorkspace)
    }

    @MainActor func testInsufficientLabelSpaceKeepsTheDraftBeforeLaunchingAnyShell() async throws {
        _ = NSApplication.shared
        let app = AkittyApplication(workspaceClient: WorkspaceClient(helper: URL(fileURLWithPath: "/usr/bin/false"), environment: [:]))
        let form = AkittyApplication.WorkspaceCreationForm()
        form.name.stringValue = "project"
        form.folder.stringValue = "/tmp"
        form.layout.selectItem(at: 4)
        for n in 0..<(WorkspacePaneLabels.limit - 4) {
            let key = WorkspacePaneLabels.Key(host: nil, name: "old-\(n)", workspaceID: String(repeating: "a", count: 64), pane: 1)
            try app.workspacePaneLabels.set("Busy", for: key)
        }
        XCTAssertNoThrow(try app.workspacePaneLabels.checkSpace(for: .three))
        await submit(form, to: app, then: .labelLimit)
        XCTAssertTrue(app.windows.isEmpty)
    }

    @MainActor func testStarterNamesAreTemporaryUntilRememberedIndividually() async throws {
        let (fixture, helper, env) = try await newWorkspace(layouts: true)
        let app = AkittyApplication(workspaceClient: WorkspaceClient(helper: helper, environment: env))
        let fresh = AkittyApplication()
        let suite = "StarterLabels.\(UUID())"
        app.workspaceDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            for owner in [fixture, app, fresh] { owner.windows.forEach { $0.window?.close() } }
            app.workspaceDefaults.removePersistentDomain(forName: suite)
        }
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["HOME"])).appendingPathComponent("labels")
        app.loadPaneLabels(directory: directory)
        try await settleLabels(app)
        let form = AkittyApplication.WorkspaceCreationForm()
        form.name.stringValue = "project"
        form.layout.selectItem(at: 3)
        await submit(form, to: app)
        let owner = try XCTUnwrap(app.windows.last)
        try await waitForLayout(owner, count: 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let target = try XCTUnwrap(owner.workspace)
        owner.editWorkspacePaneLabel()
        let editor = try XCTUnwrap(owner.paneLabelEditor)
        XCTAssertEqual(editor.field.stringValue, "Agent")
        XCTAssertEqual(editor.remember.state, .off)
        editor.remember.performClick(nil)
        editor.save.performClick(nil)
        try await settleLabels(app)
        XCTAssertEqual(app.workspacePaneLabels.saved.count, 1)
        owner.window?.close()
        app.paneLabelStorage = nil
        fresh.loadPaneLabels(directory: directory)
        try await settleLabels(fresh)
        let restored = try await reattach(fresh, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.panes.map { fresh.workspacePaneLabels.label(for: $0.terminal.session) }, ["Agent", nil, nil])
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testStarterDialogLaunchesOnlyTheChosenShellsAndAttachesToTheSameProject() async throws {
        let (fixture, helper, env) = try await newWorkspace(layouts: true)
        defer { fixture.windows.forEach { $0.window?.close() } }
        let project = URL(fileURLWithPath: try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"])).appendingPathComponent("測試 Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data().write(to: project.appendingPathComponent("starter-marker"))
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        let host = UserDefaults.standard.string(forKey: "lastWorkspaceHost")
        defer {
            UserDefaults.standard.set(host, forKey: "lastWorkspaceHost")
            app.windows.forEach { $0.window?.close() }
        }
        let choices: [(WorkspaceStarter, [String])] = [
            (.three, []), (.five, []), (.three, ["Agent", "Tests", "Logs"]),
            (.five, ["Agent 1", "Agent 2", "Agent 3", "Tests", "Logs"]),
        ]
        for (index, choice) in choices.enumerated() {
            let (starter, labels) = choice
            let form = AkittyApplication.WorkspaceCreationForm()
            form.name.stringValue = "project"
            form.folder.stringValue = project.path
            form.layout.selectItem(at: index + 1)
            await submit(form, to: app)
            let owner = try XCTUnwrap(app.windows.last)
            try await waitForLayout(owner, count: starter.count)
            let layout = try XCTUnwrap(owner.workspaceLayout())
            XCTAssertEqual(layout.tabs.map(\.panes.count), starter == .three ? [2, 1] : [2, 2, 1])
            XCTAssertEqual(layout.selected, 1)
            XCTAssertEqual(owner.focusedTerminal?.session.workspacePane?.id, 1)
            let target = try XCTUnwrap(owner.workspace)
            let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
            let sessions = owner.panes.map(\.terminal.session)
            XCTAssertEqual(sessions.compactMap(app.workspacePaneLabels.label), labels)
            XCTAssertTrue(sessions.compactMap(WorkspacePaneLabels().label).isEmpty)
            XCTAssertEqual(app.workspacePaneLabels.saved.count, 0)
            if let first = labels.first {
                XCTAssertTrue(owner.tabChips.first?.accessibilityLabel()?.contains("[\(first)]") == true)
                XCTAssertTrue(owner.workspaceBar?.identity.toolTip?.contains(first) == true)
                XCTAssertFalse(try XCTUnwrap(owner.window).title.contains(first))
                XCTAssertFalse(sessions.contains { $0.workspaceLabel?.contains("[") == true })
                let diagnostics = try XCTUnwrap(WorkspaceDiagnostics(window: owner)).encoded()
                XCTAssertFalse(String(decoding: diagnostics, as: UTF8.self).contains("Logs"))
                try await checkExport(diagnostics, active: starter.count, matches: true)
                var copy = WorkspacePaneLabels()
                let last = try XCTUnwrap(sessions.last)
                try copy.set("Custom", for: XCTUnwrap(WorkspacePaneLabels.Key(last)))
                XCTAssertThrowsError(try copy.apply(starter, to: sessions))
                XCTAssertEqual(sessions.compactMap(copy.label), ["Custom"], "No partial labels after a concurrent edit")
                copy = WorkspacePaneLabels()
                XCTAssertThrowsError(try copy.apply(starter, to: Array(repeating: last, count: starter.count)))
                try copy.apply(starter, to: sessions.reversed())
                XCTAssertEqual(sessions.compactMap(copy.label), labels, "Map by pane identity, independent of traversal order")
            }
            func pid(_ screen: Snapshot) -> Int? {
                guard let line = screen.lines.first(where: { $0.hasPrefix("STARTER=") }) else { return nil }
                return Int(line.dropFirst(8).prefix { $0.isNumber })
            }
            var processes = [UInt32: Int]()
            for view in owner.panes.map(\.terminal) {
                XCTAssertFalse(view.session.acceptsLocalAgentRequests)
                XCTAssertEqual(view.inputCount, 0)
                view.send("test -f starter-marker && printf '\\nSTARTER=%d\\n' \"$$\"\r")
                let output = try await waitForScreen(view) { pid($0) != nil }
                processes[try XCTUnwrap(view.session.workspacePane?.id)] = try XCTUnwrap(pid(output))
            }
            XCTAssertEqual(Set(processes.values).count, starter.count)
            owner.window?.close()
            for _ in 0..<200 {
                if try await client.list(host: nil).contains(where: { $0.workspace_id == identity && !$0.attached }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let opening = try await client.open(target, create: false, directory: nil, instance: nil,
                                                workspaceID: identity, allowRequests: false, preferences: .init())
            let restored = try app.showWorkspaceTerminal(opening)
            try await waitForLayout(restored, count: starter.count)
            XCTAssertEqual(restored.workspaceLayout()?.tabs.map(\.panes), layout.tabs.map(\.panes))
            XCTAssertEqual(restored.focusedTerminal?.session.workspacePane?.id, 1)
            XCTAssertEqual(restored.panes.compactMap { app.workspacePaneLabels.label(for: $0.terminal.session) }, labels)
            for view in restored.panes.map(\.terminal) {
                let id = try XCTUnwrap(view.session.workspacePane?.id)
                let output = try await waitForScreen(view) { pid($0) != nil }
                XCTAssertEqual(pid(output), processes[id])
            }
            let session = try XCTUnwrap(restored.active?.session)
            _ = try await Task.detached { try session.endWorkspace() }.value
            restored.window?.close()
        }
    }

    @MainActor func testStarterRejectsIncompatibleHelpersBeforeLaunchAndNeverRetriesAnUnknownCreation() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("relay"), log = root.appendingPathComponent("operations")
        let source = #"""
        #!/usr/bin/env python3
        import json, os, struct, sys, time
        mode = os.environ["SCENARIO"]
        while header := sys.stdin.buffer.read(4):
            request = json.loads(sys.stdin.buffer.read(struct.unpack(">I", header)[0]))
            op = request["op"]
            with open(os.environ["LOG"], "a") as log:
                print(op, request.get("starter", "-"), file=log)
            if op == "hello":
                data = dict(protocol=1, workspace_layouts=True, workspace_ids=True, local_approval=False,
                            pane_limit=2 if mode == "small" else 8,
                            pty_limit=4 if mode == "account" else 64 if mode == "newer" else 32)
                if mode != "old":
                    data["workspace_starters"] = True
            elif mode == "stall":
                time.sleep(5)
                break
            elif mode == "lost":
                break
            elif mode == "refused":
                data = None
            else:
                data = dict(workspace_id="a" * 64, layout=dict(selected=1,
                            tabs=[dict(panes=[1], focused=1, weights=[1])]))
            reply = dict(version=1, ok=True, data=data) if data else dict(version=1, ok=False, error="Limit reached.")
            payload = json.dumps(reply).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(payload)) + payload)
            sys.stdout.buffer.flush()
        """#
        try source.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let target = WorkspaceTarget(host: nil, name: "project")
        for scenario in ["old", "small", "account", "newer", "review", "refused", "lost", "stall", "wrong-layout", "attach", "ssh"] {
            try Data().write(to: log)
            var env = ProcessInfo.processInfo.environment
            env["LOG"] = log.path; env["SCENARIO"] = scenario
            let client = WorkspaceClient(helper: helper, environment: env)
            if ["old", "review", "lost", "stall", "wrong-layout"].contains(scenario) {
                let form = AkittyApplication.WorkspaceCreationForm()
                form.name.stringValue = target.name
                form.folder.stringValue = "/tmp"
                form.layout.selectItem(at: 2)
                let app = AkittyApplication(workspaceClient: client)
                let expected: ExpectedDialog = scenario == "old" ? .layout : scenario == "review" ? .review : .interrupted
                if scenario == "stall" {
                    // Cancel only after the relay has received the complete
                    // create. A generic cancellation would hide an unknown outcome.
                    let task = Task { @MainActor in await submit(form, to: app, then: expected) }
                    for _ in 0..<200 {
                        if try String(contentsOf: log, encoding: .utf8).contains("create_starter five\n") { break }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    XCTAssertTrue(try String(contentsOf: log, encoding: .utf8).contains("create_starter five\n"))
                    task.cancel()
                    await task.value
                } else {
                    await submit(form, to: app, then: expected)
                }
                XCTAssertTrue(app.windows.isEmpty)
            } else {
                let remote = WorkspaceTarget(host: "test.invalid", name: "project")
                do {
                    let opening = try await client.open(scenario == "ssh" ? remote : target, create: scenario != "attach",
                        directory: nil, instance: nil, allowRequests: false, preferences: .init(), starter: .five)
                    opening.discard()
                    XCTFail("Unexpected success for \(scenario)")
                } catch {
                    if scenario == "small" { XCTAssertEqual(error as? WorkspaceClient.UnsupportedStarter, .capacity(2)) }
                    if scenario == "account" { XCTAssertEqual(error as? WorkspaceClient.UnsupportedStarter, .capacity(4)) }
                    if scenario == "newer" { XCTAssertEqual(error as? WorkspaceClient.UnsupportedStarter, .layout) }
                    if scenario == "refused" { XCTAssertEqual(error.localizedDescription, "Limit reached.") }
                    if scenario == "attach" || scenario == "ssh" {
                        XCTAssertTrue(error.localizedDescription.contains("only when creating"))
                    }
                }
            }
            let operations = try String(contentsOf: log, encoding: .utf8)
            switch scenario {
            case "attach", "ssh": XCTAssertEqual(operations, "")
            case "small", "account", "newer", "old", "review": XCTAssertEqual(operations, "hello -\n")
            default: XCTAssertEqual(operations, "hello -\ncreate_starter five\n")
            }
        }
    }

    @MainActor func testFivePaneStarterRestoresEditedFocusDividersAndOrder() async throws {
        let (fixture, helper, env) = try await newWorkspace(layouts: true)
        defer { fixture.windows.forEach { $0.window?.close() } }
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "edited")
        let group = try await client.open(target, create: true, directory: nil, instance: nil,
                                          allowRequests: false, preferences: .init(), starter: .five)
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 5)
        let initial = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(initial.selected, 1)
        XCTAssertEqual(initial.tabs.map(\.panes), [[1, 2], [3, 4], [5]])
        let identity = try XCTUnwrap(owner.active?.session.workspacePane?.attachment.workspaceID)
        let edits: [(tab: Int, focus: UInt32, ratio: CGFloat?)] = [(0, 2, 0.37), (1, 4, 0.65), (2, 5, nil)]
        for edit in edits {
            owner.selectTab(at: edit.tab)
            owner.window?.layoutIfNeeded()
            if let ratio = edit.ratio {
                let split = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? NSSplitView)
                let available = split.bounds.width - split.dividerThickness
                split.setPosition(available * ratio, ofDividerAt: 0)
                owner.window?.layoutIfNeeded()
            }
            let focus = try XCTUnwrap(owner.panes.first { $0.terminal.session.workspacePane?.id == edit.focus }?.terminal)
            owner.focus(focus)
            XCTAssertEqual(owner.active?.session.workspacePane?.id, edit.focus)
        }
        let edited = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(edited.selected, 5)
        XCTAssertEqual(edited.tabs.map(\.focused), [2, 4, 5])
        owner.window?.close()
        var detached = false
        for _ in 0..<200 where !detached {
            detached = try await client.list(host: nil).contains { $0.workspace_id == identity && !$0.attached }
            if !detached { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(detached)
        let opening = try await client.open(target, create: false, directory: nil, instance: nil,
                                            workspaceID: identity, allowRequests: false, preferences: .init())
        let restored = try app.showWorkspaceTerminal(opening)
        try await waitForLayout(restored, count: 5)
        let layout = try XCTUnwrap(restored.workspaceLayout())
        XCTAssertEqual(layout.selected, 5)
        XCTAssertEqual(layout.tabs.map(\.focused), [2, 4, 5])
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 5)
        for edit in edits {
            restored.selectTab(at: edit.tab)
            restored.window?.layoutIfNeeded()
            XCTAssertEqual(restored.active?.session.workspacePane?.id, edit.focus)
            let current = try XCTUnwrap(restored.workspaceLayout())
            XCTAssertEqual(current.selected, edit.focus)
            XCTAssertEqual(current.tabs.map(\.panes), [[1, 2], [3, 4], [5]])
            XCTAssertEqual(current.tabs.map(\.focused), [2, 4, 5])
            if let ratio = edit.ratio {
                let split = try XCTUnwrap(restored.tabs.selectedTabViewItem?.view as? NSSplitView)
                let available = split.bounds.width - split.dividerThickness
                XCTAssertGreaterThan(available, 100)
                XCTAssertEqual(split.arrangedSubviews[0].frame.width, available * ratio, accuracy: 1)
            }
        }
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
