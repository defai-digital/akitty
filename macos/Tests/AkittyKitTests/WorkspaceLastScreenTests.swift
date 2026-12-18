import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor private func alertButton(in view: NSView, titled title: String) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for subview in view.subviews {
            if let button = alertButton(in: subview, titled: title) { return button }
        }
        return nil
    }

    @MainActor func lastScreenField(in window: NSWindow) throws -> NSTextView {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        return try XCTUnwrap(all(try XCTUnwrap(sheet.contentView)).compactMap { $0 as? NSTextView }
            .first { $0.accessibilityIdentifier() == "workspace-last-screen-content" })
    }

    @MainActor func testLastScreenLimitsUTF8WithoutSplittingGraphemesOrAddingNoticesToCopiedText() {
        let exact = String(repeating: "界", count: WorkspaceLastScreen.byteLimit / 3)
        let (complete, truncated) = WorkspaceLastScreen.visibleText([exact, ""])
        XCTAssertFalse(truncated)
        XCTAssertEqual(complete.utf8.count, WorkspaceLastScreen.byteLimit)
        for lines in [[exact + "e\u{301}"], [exact, "x"], [exact + "👩🏽‍💻"]] {
            let result = WorkspaceLastScreen.visibleText(lines)
            XCTAssertTrue(result.truncated)
            XCTAssertEqual(result.text, lines.count == 1 ? exact : exact + "\n")
        }
    }

    @MainActor func testLastScreenCopiesOnlyPlainVisibleRowsOnAnExplicitChoice() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); board.releaseGlobally() }
        let rows = ["literal <b>text</b>", "", "https://example.org 你好 👩🏽‍💻 e\u{301}"]
        let target = WorkspaceTarget(host: "build", name: "sample")
        let wide = String(repeating: "界", count: WorkspaceLastScreen.byteLimit / 3)
        for title in ["Done", "Copy All", "Copy Shown Text"] {
            board.clearContents(); board.setString("unchanged", forType: .string)
            let truncated = title == "Copy Shown Text"
            let input = truncated ? [wide + "👩🏽‍💻"] : rows
            let expected = truncated ? wide : rows.joined(separator: "\n")
            WorkspaceLastScreen.present(in: window, target: target, pane: 7, lines: input, pasteboard: board)
            let field = try lastScreenField(in: window)
            XCTAssertEqual(field.string, expected)
            XCTAssertTrue(field.isSelectable)
            XCTAssertFalse(field.isRichText)
            XCTAssertFalse(field.isEditable)
            XCTAssertFalse(field.isAutomaticLinkDetectionEnabled)
            XCTAssertNil(field.textStorage?.attribute(.link, at: 23, effectiveRange: nil))
            XCTAssertEqual(board.string(forType: .string), "unchanged")
            let sheet = try XCTUnwrap(window.attachedSheet)
            WorkspaceLastScreen.present(in: window, target: target, pane: 8, lines: ["other"], pasteboard: board)
            XCTAssertEqual(window.sheets.count, 1)
            let choice = try XCTUnwrap(alertButton(in: XCTUnwrap(sheet.contentView), titled: title))
            if title != "Done" { XCTAssertTrue(choice.keyEquivalent.isEmpty) }
            choice.performClick(nil)
            for _ in 0..<100 where !window.sheets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(window.sheets.isEmpty)
            XCTAssertEqual(board.string(forType: .string), title == "Done" ? "unchanged" : expected)
        }
    }

    @MainActor func testDisconnectedPaneOpensItsOwnLastRowsAndNeverAcceptsDropOrComposition() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        try await waitForLayout(owner, count: 1)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let window = try XCTUnwrap(owner.window)
        let view = try XCTUnwrap(owner.focusedTerminal)
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertTrue(bar.lastScreen.isHidden)
        XCTAssertEqual(view.session.workspacePane?.id, 2)
        view.send("printf '\\n%s%s\\n' frozen- 界面\r")
        let before = try await waitForScreen(view) { $0.lines.contains { $0.hasPrefix("frozen-界面") } }
        let row = try XCTUnwrap(before.lines.firstIndex { $0.hasPrefix("frozen-界面") })
        view.selectCells(from: (row, 0), to: (row, 5))
        _ = try await waitForScreen(view) { $0.cells.filter(\.selected).map(\.text).joined() == "frozen" }
        XCTAssertEqual(view.accessibilitySelectedText(), "frozen")
        let count = view.inputCount
        let range = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("輸入", selectedRange: range, replacementRange: range)
        XCTAssertTrue(view.hasMarkedText())
        // A failed extension queued on the same turn as the disconnect must
        // leave the completed selection available for copy.
        view.selectCells(from: (row, 0), to: (row, before.cols))
        try XCTUnwrap(view.session.workspacePane?.attachment).disconnect()
        view.poll()
        for _ in 0..<100 where !view.workspaceDisconnectReported { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(view.workspaceDisconnectReported)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.accessibilitySelectedText(), "frozen")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("drop", forType: .string)
        XCTAssertFalse(view.acceptDrop(from: board))
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/tmp") as NSURL])
        XCTAssertFalse(view.acceptDrop(from: board))
        view.setMarkedText("晚到", selectedRange: range, replacementRange: range)
        view.insertText("no input", replacementRange: range)
        view.paste("no\npaste")
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.inputCount, count)
        XCTAssertNil(window.attachedSheet)
        XCTAssertTrue(bar.lastScreen.isEnabled)
        XCTAssertTrue(bar.lastScreen.accessibilityLabel()?.contains("pane 2") == true)
        bar.lastScreen.performClick(nil)
        let field = try lastScreenField(in: window)
        XCTAssertEqual(field.string, before.lines.joined(separator: "\n"))
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .alertFirstButtonReturn)
    }

    @MainActor func testDisconnectedWriterRetiresOnlyItsOwnPasteAndClipboardPromptsAndIgnoresLateAnswers() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let suite = "workspace-transfer-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("unchanged", forType: .string)
        for action in ["withdraw", "late", "program", "late-program", "unrelated"] {
            let opening = try await Task.detached {
                let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
                try connection.hello()
                let response = try connection.payload(["op": "create_layout", "name": action, "shell": "/bin/sh"])
                return try WorkspaceAttachment.open(.init(host: nil, name: action), data: connection, response: response)
            }.value
            let session = try XCTUnwrap(opening.sessions.first)
            let view = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false,
                                        initial: TerminalPreferences(), defaults: defaults, workspaceSession: session, pasteboard: board)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = view
            defer { view.shutdown(); window.close() }
            var snapshot = try await waitForScreen(view) { _ in true }
            let program = action.hasSuffix("program")
            if action == "unrelated" {
                let other = NSAlert()
                other.messageText = "Another action"
                other.beginSheetModal(for: window) { _ in }
            } else if program {
                snapshot.clipboard = ["from program"]
                view.applySnapshot(.success(snapshot))
            } else {
                view.paste("one\ntwo")
            }
            let sheet = try XCTUnwrap(window.attachedSheet)
            if action.hasPrefix("late") {
                let title = program ? "Always allow (change in Settings)" : "Don't ask again"
                try XCTUnwrap(alertButton(in: XCTUnwrap(sheet.contentView), titled: title)).state = .on
            }
            try XCTUnwrap(session.workspacePane?.attachment).disconnect()
            if action.hasPrefix("late") {
                window.endSheet(sheet, returnCode: program ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            }
            view.poll()
            for _ in 0..<100 where !view.workspaceDisconnectReported { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(view.workspaceDisconnectReported)
            if action == "unrelated" {
                XCTAssertTrue(window.attachedSheet === sheet)
                window.endSheet(sheet, returnCode: .cancel)
            }
            for _ in 0..<100 where !window.sheets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(window.sheets.isEmpty)
            XCTAssertEqual(view.inputCount, 0)
            XCTAssertTrue(TerminalPreferences.load(from: defaults).confirmPaste)
            XCTAssertTrue(TerminalPreferences.load(from: defaults).confirmClipboardWrite)
            XCTAssertEqual(board.string(forType: .string), "unchanged")
        }
    }

    @MainActor func testHistoryWrittenWhileDisconnectedReturnsInOrderOnlyOnExplicitAttach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first), target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        let view = try XCTUnwrap(owner.active)
        let folder = try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"])
        let count = max(128, (view.snapshot?.rows ?? 24) * 3)
        // Block the producer on a private marker until the writer is gone,
        // then wait for the final write before opening the next attachment.
        let command = """
        printf '\\npaused=%s\\n' "$$"; i=0; \
        while [ ! -f '\(folder)/go' ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i+1)); done; \
        i=1; while [ "$i" -le \(count) ]; do printf 'row-%04d\\n' "$i"; i=$((i+1)); done; \
        printf 'done=%s\\n' "$$"; : >'\(folder)/done'
        """
        view.send(command + "\r")
        let frozen = try await waitForScreen(view) { $0.lines.contains { $0.hasPrefix("paused=") } }
        let pid = try XCTUnwrap(frozen.lines.first { $0.hasPrefix("paused=") }?.dropFirst(7).prefix { $0.isNumber })
        XCTAssertFalse(pid.isEmpty)
        try XCTUnwrap(view.session.workspacePane?.attachment).disconnect()
        view.poll()
        for _ in 0..<100 where !view.workspaceDisconnectReported { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(view.workspaceDisconnectReported)
        let previous = view.session
        do {
            try await Task.detached { try previous.input("printf 'unexpected-input\\n'\r") }.value
            XCTFail("A retired connection must refuse writes even before a new attachment.")
        } catch {
            XCTAssertTrue(previous.workspaceDisconnected)
        }
        try Data().write(to: URL(fileURLWithPath: folder + "/go"), options: .withoutOverwriting)
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: folder + "/done") {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder + "/done"))
        XCTAssertEqual(view.snapshot?.lines, frozen.lines)
        owner.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let pane = try XCTUnwrap(restored.active), session = pane.session
        let latest = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("done=\(pid)") } }
        XCTAssertGreaterThan(latest.history, latest.rows)
        let lines = try await readWorkspacePages(pane, from: latest.history)
        XCTAssertFalse(lines.contains { $0.contains("unexpected-input") })
        let numbers = lines.filter { $0.hasPrefix("row-") }.map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(numbers, (1...count).map { String(format: "row-%04d", $0) })
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func readWorkspacePages(_ pane: TerminalView, from offset: Int) async throws -> [String] {
        let session = pane.session
        func scroll(_ delta: Int, to offset: Int) async throws -> Snapshot {
            _ = try await Task.detached { try session.call("scroll", ["lines": delta]) }.value
            return try await waitForScreen(pane) { $0.offset == offset }
        }
        var screen = try await scroll(offset, to: offset)
        var lines = screen.lines
        while screen.offset > 0 {
            let step = min(screen.rows, screen.offset)
            guard step > 0 else { throw AkittyError.core("Empty history page.") }
            screen = try await scroll(-step, to: screen.offset - step)
            lines += screen.lines.suffix(step)
        }
        return lines
    }
}
