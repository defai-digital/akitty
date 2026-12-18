import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func settleLabels(_ app: AkittyApplication) async throws {
        for _ in 0..<300 where app.paneLabelStorage?.busy == true || app.windows.contains(where: { $0.paneLabelEditor != nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.paneLabelStorage?.busy, false)
        XCTAssertNil(app.paneLabelStorage?.warning)
    }

    @MainActor func testWorkspacePaneLabelAcceptsSaveDuringUnrelatedWriteAndDrainsOnQuit() async throws {
        let (app, _, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["HOME"])).appendingPathComponent("labels")
        let files = PrivateMetadataFiles(directory: directory, kind: .paneLabels, byteLimit: SavedPaneLabels.byteLimit)
        let store = PaneLabelStorage(files: files)
        app.paneLabelStorage = store
        let owner = try XCTUnwrap(app.windows.first)
        let host = try XCTUnwrap(owner.window)
        try await waitForLayout(owner, count: 1)
        let terminal = try XCTUnwrap(owner.focusedTerminal)
        let key = try XCTUnwrap(WorkspacePaneLabels.Key(terminal.session))
        owner.editWorkspacePaneLabel()
        let editor = try XCTUnwrap(owner.paneLabelEditor)
        editor.field.stringValue = "Compiler"
        editor.remember.state = .on
        let sheet = try XCTUnwrap(host.attachedSheet)
        let other = WorkspacePaneLabels.Key(host: nil, name: "other", workspaceID: String(repeating: "a", count: 64), pane: 2)
        do {
            files.queue.suspend()
            defer { files.queue.resume() }
            store.apply(.set(other, "Logs")) { _ in }
            XCTAssertTrue(store.busy)
            host.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            for _ in 0..<150 where owner.paneLabelEditor != nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(owner.paneLabelEditor)
            XCTAssertFalse(app.canClearSavedPaneLabels)
        }
        var reply: Bool?
        XCTAssertEqual(app.requestTermination(terminals: [terminal], window: host) { reply = $0 }, .terminateLater)
        for _ in 0..<300 where reply == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(reply, true)
        XCTAssertFalse(store.busy)
        let saved = try SavedPaneLabels.decode(Data(contentsOf: directory.appendingPathComponent("pane-labels.json")), now: Date())
        XCTAssertEqual(saved.label(for: other), "Logs")
        XCTAssertEqual(saved.label(for: key), "Compiler")
    }
}

extension WorkspaceTests {
    @MainActor private func answerClearLabels(_ app: AkittyApplication, _ answer: NSApplication.ModalResponse,
                                               onConfirmation: @escaping @MainActor () -> Void = {}) {
        var answered = false
        let timer = Timer(timeInterval: 0.025, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                guard !answered, window.identifier?.rawValue == "clear-saved-pane-labels" else {
                    XCTFail("Unexpected modal while clearing labels")
                    NSApp.abortModal()
                    return
                }
                answered = true
                XCTAssertEqual(window.defaultButtonCell?.title, "Cancel")
                onConfirmation()
                NSApp.stopModal(withCode: answer)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        app.clearSavedPaneLabels(nil)
        XCTAssertTrue(answered)
    }

    @MainActor func testWorkspacePaneLabelConsentSurvivesOnlyForTheSelectedLivePane() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        let restored = AkittyApplication()
        defer { [app, restored].forEach { $0.windows.forEach { $0.window?.close() } } }
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["HOME"])).appendingPathComponent("labels")
        let file = directory.appendingPathComponent("pane-labels.json")
        let owner = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        app.loadPaneLabels(directory: directory)
        try await settleLabels(app)
        func edit(_ controller: TerminalWindow, _ app: AkittyApplication, _ value: String, wasSaved: Bool, save: Bool) async throws {
            controller.editWorkspacePaneLabel()
            let editor = try XCTUnwrap(controller.paneLabelEditor)
            XCTAssertFalse(app.canClearSavedPaneLabels)
            XCTAssertTrue(editor.remember.isEnabled)
            XCTAssertEqual(editor.remember.state, wasSaved ? .on : .off)
            XCTAssertEqual(editor.remember.accessibilityIdentifier(), "workspace-pane-label-remember")
            if wasSaved != save { editor.remember.performClick(nil) }
            editor.field.stringValue = value
            editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            XCTAssertTrue(editor.save.isEnabled)
            editor.save.performClick(nil)
            try await settleLabels(app)
            XCTAssertNil(controller.paneLabelEditor)
        }
        try await edit(owner, app, "Temporary", wasSaved: false, save: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let session = try XCTUnwrap(owner.focusedTerminal?.session)
        let targetLabel = try XCTUnwrap(session.workspaceLabel)
        try await edit(owner, app, "Tests", wasSaved: false, save: true)
        XCTAssertEqual(app.workspacePaneLabels.saved.count, 1)
        XCTAssertEqual(session.workspaceLabel, targetLabel)
        XCTAssertEqual(owner.tabChips.first?.label, "\(targetLabel) [Tests]")
        let snapshot = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains("Temporary"))

        owner.window?.close()
        app.paneLabelStorage = nil
        restored.loadPaneLabels(directory: directory)
        try await settleLabels(restored)
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
        let window = try await reattach(restored, helper: helper, env: env, target: target)
        let live = try XCTUnwrap(window.focusedTerminal)
        let other = try XCTUnwrap(window.panes.first(where: { $0.terminal !== live })?.terminal)
        XCTAssertNil(restored.workspacePaneLabels.label(for: other.session))
        XCTAssertEqual(restored.workspacePaneLabels.label(for: live.session), "Tests")
        XCTAssertEqual(live.session.workspaceLabel, targetLabel)
        let overview = AgentOverviewController(source: { restored.windows }) { _, _ in }
        defer { overview.close() }
        overview.search.stringValue = "Tests"
        overview.refresh()
        XCTAssertEqual(overview.entries.map(\.row.sessionID), [live.session.id])
        try await edit(window, restored, "Build", wasSaved: true, save: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(restored.workspacePaneLabels.label(for: live.session), "Build")

        window.focus(other)
        try await edit(window, restored, "Logs", wasSaved: false, save: true)
        answerClearLabels(restored, .alertFirstButtonReturn)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        answerClearLabels(restored, .alertSecondButtonReturn)
        try await settleLabels(restored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(restored.workspacePaneLabels.label(for: live.session), "Build")
        XCTAssertNil(restored.workspacePaneLabels.label(for: other.session))

        try await edit(window, restored, "Server", wasSaved: false, save: true)
        window.perform(.closePane)
        let host = try XCTUnwrap(window.window)
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(window, count: 1)
        try await settleLabels(restored)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try await edit(window, restored, "Compiler", wasSaved: false, save: true)
        restored.endWorkspace(in: window, session: live.session)
        for _ in 0..<200 where restored.windows.contains(window) { try await Task.sleep(for: .milliseconds(10)) }
        try await settleLabels(restored)
        XCTAssertFalse(restored.windows.contains(window))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

extension WorkspaceTests {
    @MainActor func testWorkspacePaneLabelClearStillCommitsWhenAWriteStartsDuringConfirmation() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AkittyApplication()
        let files = PrivateMetadataFiles(directory: directory, kind: .paneLabels, byteLimit: SavedPaneLabels.byteLimit)
        let store = PaneLabelStorage(files: files)
        app.paneLabelStorage = store
        let key = WorkspacePaneLabels.Key(host: nil, name: "compiler", workspaceID: String(repeating: "b", count: 64), pane: 1)
        try app.setPaneLabel("Original", for: key, remember: true)
        try await settleLabels(app)
        XCTAssertEqual(app.workspacePaneLabels.saved.count, 1)
        do {
            files.queue.suspend()
            defer { files.queue.resume() }
            answerClearLabels(app, .alertSecondButtonReturn) {
                store.apply(.load) { _ in }
                XCTAssertTrue(store.busy)
            }
        }
        try await settleLabels(app)
        XCTAssertEqual(app.workspacePaneLabels.saved.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("pane-labels.json").path))
    }

    @MainActor func testWorkspacePaneLabelStorageErrorKeepsTheDraftAndAllowsUnchecking() async throws {
        let (app, _, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["HOME"])).appendingPathComponent("labels")
        let file = directory.appendingPathComponent("pane-labels.json")
        let owner = try XCTUnwrap(app.windows.first)
        try await waitForLayout(owner, count: 1)
        let session = try XCTUnwrap(owner.focusedTerminal?.session)
        let key = try XCTUnwrap(WorkspacePaneLabels.Key(session))
        app.loadPaneLabels(directory: directory)
        try await settleLabels(app)
        try app.setPaneLabel("Saved", for: key, remember: true)
        try await settleLabels(app)
        let before = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        owner.editWorkspacePaneLabel()
        let editor = try XCTUnwrap(owner.paneLabelEditor)
        XCTAssertEqual(editor.remember.state, .on)
        editor.field.stringValue = "Revised"
        editor.save.performClick(nil)
        for _ in 0..<200 where owner.paneLabelEditor == nil || owner.paneLabelEditor === editor {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(app.paneLabelStorage?.warning)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let retry = try XCTUnwrap(owner.paneLabelEditor)
        XCTAssertFalse(retry === editor)
        XCTAssertEqual(retry.field.stringValue, "Revised")
        XCTAssertTrue(retry.hint.stringValue.contains("not saved"))
        XCTAssertEqual(retry.remember.state, .on)
        XCTAssertTrue(retry.remember.isEnabled)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        retry.remember.performClick(nil)
        retry.save.performClick(nil)
        try await settleLabels(app)
        XCTAssertEqual(app.workspacePaneLabels.label(for: session), "Revised")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspacePaneLabelStalledWriteCancelsQuitWithoutClosingTheShell() async throws {
        let (app, _, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let directory = URL(fileURLWithPath: try XCTUnwrap(env["HOME"])).appendingPathComponent("labels")
        let files = PrivateMetadataFiles(directory: directory, kind: .paneLabels, byteLimit: SavedPaneLabels.byteLimit)
        app.paneLabelStorage = PaneLabelStorage(files: files)
        let owner = try XCTUnwrap(app.windows.first)
        try await waitForLayout(owner, count: 1)
        let terminal = try XCTUnwrap(owner.focusedTerminal)
        let key = try XCTUnwrap(WorkspacePaneLabels.Key(terminal.session))
        var answered = false
        let timer = Timer(timeInterval: 0.025, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let dialog = NSApp.modalWindow else { return }
                XCTAssertEqual(dialog.identifier?.rawValue, "pane-label-quit-cancelled")
                answered = true
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        do {
            files.queue.suspend()
            defer { files.queue.resume() }
            try app.setPaneLabel("Compiler", for: key, remember: true)
            var reply: Bool?
            XCTAssertEqual(app.requestTermination(terminals: [terminal], window: owner.window) { reply = $0 }, .terminateLater)
            for _ in 0..<400 where reply == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(reply, false)
            XCTAssertTrue(answered)
            XCTAssertFalse(terminal.isShutdown)
            XCTAssertTrue(app.allowsTabTransfer)
        }
        try await settleLabels(app)
        XCTAssertEqual(app.workspacePaneLabels.saved.label(for: key), "Compiler")
        let session = terminal.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }
}
