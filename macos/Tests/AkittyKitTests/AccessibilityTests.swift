import AppKit
import XCTest
@testable import AkittyKit

final class AccessibilityTests: XCTestCase {
    @MainActor func testOrdinaryTerminalLabelDoesNotReadItsTitleOrOutput() throws {
        _ = NSApplication.shared
        let view = try TerminalView(headless: true, forceSoftware: true)
        defer { view.shutdown() }
        _ = try view.session.call("feed", ["text": "\u{1b}]2;Workspace title\u{7}Pane 1"])
        view.poll()
        XCTAssertEqual(view.accessibilityLabel(), "AkiTTY terminal")
        XCTAssertEqual(view.announcementInKeyWindow("Terminal shell exited."), "Terminal shell exited.")
    }

    @MainActor func testInvalidTextRangesAreRejectedBeforeCallingFoundation() throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        for range in [NSRange(location: -1, length: 1), NSRange(location: 0, length: -1),
                      NSRange(location: NSNotFound, length: 1), NSRange(location: 1, length: 0)] {
            XCTAssertNil(terminal.attributedSubstring(forProposedRange: range, actualRange: nil))
            XCTAssertNil(terminal.accessibilityString(for: range))
        }
        XCTAssertEqual(terminal.accessibilityString(for: NSRange(location: 0, length: Int.max)), "")
    }

    @MainActor func testPresentedApprovalKeepsDenyDefaultAndDenialReturnsHumanControl() async throws {
        _ = NSApplication.shared
        let controller = try TerminalWindow(app: AkittyApplication(), headless: true)
        let terminal = try XCTUnwrap(controller.panes.first?.terminal)
        let window = try XCTUnwrap(controller.window)
        defer { controller.panes.forEach { $0.terminal.shutdown() }; window.close() }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]7;file:///tmp\u{7}\u{1b}]133;A\u{7}"])
        let approval = Task { try await terminal.runAgentCommand(actor: "test-agent", command: "printf 'approval test'") }
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
        XCTAssertEqual((sheet.firstResponder as? NSButton)?.title, "Deny")
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        do { _ = try await approval.value; XCTFail("denial must not dispatch") }
        catch { XCTAssertTrue(error.localizedDescription.contains("denied")) }
        XCTAssertEqual(try terminal.session.snapshot()?.control?.owner, "human")
        let audit = try JSONSerialization.jsonObject(with: terminal.session.controlAudit()) as! [String: Any]
        XCTAssertFalse((audit["events"] as! [[String: Any]]).contains { $0["event"] as? String == "dispatched" })
    }

    @MainActor private func waitForSnapshot(_ terminal: TerminalView, until predicate: (Snapshot) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            terminal.poll()
            try await Task.sleep(nanoseconds: 20_000_000)
            if let snapshot = terminal.snapshot, predicate(snapshot) { return }
        }
        XCTFail("accessible snapshot did not update")
    }

    @MainActor func testDraggingFromEitherHalfOfAWideGlyphSelectsItsFullUTF16Range() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        _ = try terminal.session.call("feed", ["text": "x中🙂e\u{301}"])
        try await waitForSnapshot(terminal) { $0.text.hasPrefix("x中🙂e\u{301}") }

        func event(_ type: NSEvent.EventType, _ col: Int) throws -> NSEvent {
            let point = terminal.convert(NSPoint(x: 8 + (CGFloat(col) + 0.5) * terminal.cellSize.width,
                                                y: 8 + terminal.cellSize.height / 2), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for (col, expected) in [1, 1, 2, 2, 4].enumerated() {
            let point = try event(.leftMouseDown, col + 1).locationInWindow
            XCTAssertEqual(terminal.characterIndex(for: window.convertPoint(toScreen: point)), expected)
        }
        for (start, end, expected, offset) in [(2, 5, "中🙂e\u{301}", 1), (5, 2, "中🙂e\u{301}", 1),
                                               (4, 4, "🙂", 2), (3, 3, "🙂", 2), (5, 5, "e\u{301}", 4)] {
            let revision = try XCTUnwrap(terminal.snapshot?.revision)
            terminal.mouseDown(with: try event(.leftMouseDown, start))
            terminal.mouseDragged(with: try event(.leftMouseDragged, end))
            terminal.mouseUp(with: try event(.leftMouseUp, end))
            try await waitForSnapshot(terminal) { $0.revision > revision && $0.cells.contains(where: \.selected) }
            XCTAssertEqual(terminal.accessibilitySelectedText(), expected)
            let range = terminal.accessibilitySelectedTextRange()
            XCTAssertEqual(range, NSRange(location: offset, length: expected.utf16.count))
            XCTAssertEqual(terminal.accessibilityString(for: range), expected)
        }
    }

    @MainActor func testReselectingTheSameCellsAfterAnUnrelatedRowUpdateRestoresTheHighlight() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        _ = try terminal.session.call("feed", ["text": "same"])
        try await waitForSnapshot(terminal) { $0.text.hasPrefix("same") }
        terminal.selectCells(from: (0, 0), to: (0, 3))
        try await waitForSnapshot(terminal) { $0.cells.contains(where: \.selected) }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        terminal.mouseDown(with: click)
        _ = try terminal.session.call("feed", ["text": "\r\nunrelated"])
        try await waitForSnapshot(terminal) { $0.text.contains("unrelated") }
        let cleared = try XCTUnwrap(terminal.snapshot)
        XCTAssertFalse(cleared.cells.contains(where: \.selected))
        terminal.selectCells(from: (0, 3), to: (0, 0))
        try await waitForSnapshot(terminal) { $0.revision > cleared.revision }
        XCTAssertEqual(terminal.snapshot?.cells.filter(\.selected).map(\.text).joined(), "same")
        XCTAssertEqual(terminal.accessibilitySelectedTextRange(), NSRange(location: 0, length: 4))
    }

    @MainActor func testClickingAwayAlsoDropsTheSelectionInTheCore() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        _ = try terminal.session.call("feed", ["text": "same"])
        try await waitForSnapshot(terminal) { $0.text.hasPrefix("same") }
        terminal.selectCells(from: (0, 0), to: (0, 3))
        try await waitForSnapshot(terminal) { $0.cells.contains(where: \.selected) }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        terminal.mouseDown(with: click)
        // A fresh full snapshot is the core's own view, without the marks this view hid locally.
        let core = try XCTUnwrap(try terminal.session.snapshot(since: nil, base: nil))
        XCTAssertFalse(core.cells.contains(where: \.selected), "the core kept a selection nobody can see")
    }

    @MainActor func testAccessibleSelectionFollowsItsRowThroughOutputAndScrollback() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        _ = try terminal.session.call("resize", ["cols": 20, "rows": 3])
        _ = try terminal.session.call("feed", ["text": "first\r\ntarget\r\nbottom"])
        try await waitForSnapshot(terminal) { $0.rows == 3 && $0.lines[1].hasPrefix("target") }
        terminal.selectCells(from: (1, 0), to: (1, 5))
        try await waitForSnapshot(terminal) { $0.cells.contains(where: \.selected) }
        XCTAssertEqual(terminal.accessibilitySelectedTextRange(), NSRange(location: 21, length: 6))
        _ = try terminal.session.call("feed", ["text": "\r\nmore"])
        try await waitForSnapshot(terminal) { $0.lines[0].hasPrefix("target") }
        XCTAssertEqual(terminal.accessibilitySelectedTextRange(), NSRange(location: 0, length: 6))
        _ = try terminal.session.call("scroll", ["lines": 1])
        try await waitForSnapshot(terminal) { $0.offset == 1 }
        XCTAssertEqual(terminal.accessibilitySelectedTextRange(), NSRange(location: 21, length: 6))
        XCTAssertEqual(terminal.accessibilityString(for: terminal.accessibilitySelectedTextRange()), "target")
    }

    @MainActor func testResizeAndScreenChangesDiscardThePreviousSelection() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        _ = try terminal.session.call("feed", ["text": "hello world"])
        try await waitForSnapshot(terminal) { $0.text.hasPrefix("hello") }
        for resize in [true, false] {
            terminal.selectCells(from: (0, 0), to: (0, 4))
            XCTAssertEqual(terminal.accessibilitySelectedText(), "hello")
            if resize {
                _ = try terminal.session.call("resize", ["cols": 50, "rows": 12])
                try await waitForSnapshot(terminal) { $0.cols == 50 && $0.rows == 12 }
            } else {
                _ = try terminal.session.call("feed", ["text": "\u{1b}[?1049hother screen"])
                try await waitForSnapshot(terminal) { $0.alternate }
            }
            XCTAssertEqual(terminal.accessibilitySelectedText(), "")
            XCTAssertEqual(terminal.accessibilitySelectedTextRange().location, NSNotFound)
            XCTAssertFalse(try XCTUnwrap(terminal.snapshot).cells.contains(where: \.selected))
        }
        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1049l"])
        try await waitForSnapshot(terminal) { !$0.alternate }
        XCTAssertFalse(try XCTUnwrap(terminal.snapshot).cells.contains(where: \.selected))
    }

    @MainActor func testLineNavigationUsesUTF16AndRejectsInvalidRanges() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        _ = try terminal.session.call("feed", ["text": "\u{1b}[2J\u{1b}[H中文🙂e\u{301}\r\nsecond line"])
        try await waitForSnapshot(terminal) { $0.text.contains("second line") }
        let first = terminal.accessibilityRange(forLine: 0), second = terminal.accessibilityRange(forLine: 1)
        XCTAssertTrue(try XCTUnwrap(terminal.accessibilityString(for: first)).hasPrefix("中文🙂e\u{301}"))
        XCTAssertTrue(try XCTUnwrap(terminal.accessibilityString(for: second)).hasPrefix("second line"))
        XCTAssertEqual(second.location, first.length)
        XCTAssertEqual(terminal.accessibilityLine(for: first.length - 1), 0, "newline belongs to the preceding line")
        XCTAssertTrue(try XCTUnwrap(terminal.accessibilityString(for: first)).hasSuffix("\n"))
        XCTAssertEqual(terminal.accessibilityLine(for: second.location), 1)
        XCTAssertEqual(terminal.accessibilityLine(for: terminal.accessibilityNumberOfCharacters()), terminal.snapshot!.lines.count - 1)
        for index in [-1, NSNotFound, terminal.accessibilityNumberOfCharacters() + 1] {
            XCTAssertEqual(terminal.accessibilityLine(for: index), NSNotFound)
        }
        for line in [-1, NSNotFound, terminal.snapshot!.lines.count] {
            XCTAssertEqual(terminal.accessibilityRange(forLine: line).location, NSNotFound)
        }
        XCTAssertNil(terminal.accessibilityString(for: NSRange(location: NSNotFound, length: 1)))
        XCTAssertEqual(terminal.accessibilityNumberOfCharacters(), terminal.snapshot!.text.utf16.count)
        let snapshot = try XCTUnwrap(terminal.snapshot)
        let ranges = snapshot.lines.indices.map { terminal.accessibilityRange(forLine: $0) }
        let parts = try ranges.map { try XCTUnwrap(terminal.accessibilityString(for: $0)) }
        XCTAssertEqual(parts.joined(), snapshot.text)
        for (row, range) in ranges.enumerated() where range.length > 0 {
            XCTAssertEqual(terminal.accessibilityLine(for: range.location), row)
            XCTAssertEqual(terminal.accessibilityLine(for: NSMaxRange(range) - 1), row)
        }
        XCTAssertEqual(terminal.accessibilityInsertionPointLineNumber(), 1)
    }

    @MainActor func testAnnouncementsDistinguishHostControlFromUnverifiedProgramReports() throws {
        let session = try TerminalSession(headless: true)
        defer { try? session.close() }
        let human = try XCTUnwrap(session.snapshot())
        _ = try session.acquireControl(actor: "coding-agent")
        let leased = try XCTUnwrap(session.snapshot())
        XCTAssertTrue(TerminalView.accessibilityAnnouncement(previous: human, next: leased)?.contains("controlled by coding-agent") == true)
        _ = try session.call("feed", ["text": "\u{1b}]771;{\"mark\":\"busy\"}\u{7}"])
        let busy = try XCTUnwrap(session.snapshot())
        XCTAssertNil(TerminalView.accessibilityAnnouncement(previous: leased, next: busy))
        _ = try session.call("feed", ["text": "arbitrary terminal output\r\n"])
        XCTAssertNil(TerminalView.accessibilityAnnouncement(previous: busy, next: try XCTUnwrap(session.snapshot())))
        _ = try session.call("feed", ["text": "\u{1b}]771;{\"mark\":\"idle\"}\u{7}"])
        let idle = try XCTUnwrap(session.snapshot())
        XCTAssertEqual(TerminalView.accessibilityAnnouncement(previous: busy, next: idle), "Program reports it is idle.")
        _ = try session.call("feed", ["text": "\u{1b}]771;{\"mark\":\"error\"}\u{7}"])
        let error = try XCTUnwrap(session.snapshot())
        XCTAssertEqual(TerminalView.accessibilityAnnouncement(previous: idle, next: error), "Program reports an error.")
        XCTAssertNil(TerminalView.accessibilityAnnouncement(previous: error, next: error))
        XCTAssertNil(TerminalView.accessibilityAnnouncement(previous: nil, next: error))
        try session.reclaimControl()
        XCTAssertTrue(TerminalView.accessibilityAnnouncement(previous: error, next: try XCTUnwrap(session.snapshot()))?.contains("have not been stopped") == true)
    }

    @MainActor func testApprovalShowsExactContextAndDefaultsToDeny() throws {
        _ = NSApplication.shared
        let request = AgentCommandRequest(sessionID: 7, actor: "coding-agent", command: "printf 'review me'", cwd: "/tmp")
        let alert = AgentCommandHost.approvalAlert(request)
        XCTAssertTrue(alert.messageText.contains(request.actor))
        XCTAssertTrue(alert.informativeText.contains(request.command))
        XCTAssertTrue(alert.informativeText.contains("Terminal 7"))
        XCTAssertTrue(alert.informativeText.contains("Directory reported by shell: /tmp"))
        XCTAssertTrue(alert.window.defaultButtonCell === alert.buttons[1].cell)
        XCTAssertTrue(alert.window.initialFirstResponder === alert.buttons[1])
        XCTAssertEqual(alert.buttons[0].keyEquivalent, "")
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\r")
        XCTAssertTrue(alert.buttons[0].accessibilityHelp()?.contains("exact command once") == true)
    }
}
