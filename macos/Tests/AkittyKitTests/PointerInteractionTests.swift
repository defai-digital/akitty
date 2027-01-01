import AppKit
import XCTest
@testable import AkittyKit

final class PointerInteractionTests: XCTestCase {
    @MainActor private func wait(_ terminal: TerminalView, attempts: Int = 150, until predicate: (Snapshot) -> Bool) async throws {
        for _ in 0..<attempts {
            terminal.poll()
            try await Task.sleep(nanoseconds: 20_000_000)
            if let snapshot = terminal.snapshot, predicate(snapshot) { return }
        }
        XCTFail("terminal snapshot did not update")
    }
    @MainActor func testPaneMenuCopiesOnlyFixedPhrasesAndRespectsMouseTracking() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false,
                                        initial: TerminalPreferences(), pasteboard: board)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        func click(_ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 16, y: 16),
                modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;PRIVATE_TITLE\u{7}SECRET"])
        try await wait(terminal) { $0.text.contains("SECRET") }
        board.setString("original", forType: .string)
        let menu = try XCTUnwrap(terminal.menu(for: click()))
        let phrases = try XCTUnwrap(menu.item(withTitle: "Copy Siri Phrase")?.submenu)
        let expected = ["List terminals in AkiTTY", "Get terminal status in AkiTTY"]
        XCTAssertEqual(phrases.items.map(\.title), expected)
        XCTAssertEqual(phrases.items.last?.subtitle, "Choose a pane if Siri asks.")
        XCTAssertEqual(board.string(forType: .string), "original")
        for (index, item) in phrases.items.enumerated() {
            XCTAssertTrue(item.target === terminal)
            phrases.performActionForItem(at: index)
            XCTAssertEqual(board.string(forType: .string), expected[index])
        }
        terminal.selectCells(from: (0, 0), to: (0, 5))
        try await wait(terminal) { _ in terminal.accessibilitySelectedText() == "SECRET" }
        let selection = try XCTUnwrap(terminal.menu(for: click()))
        XCTAssertEqual(selection.items.first?.title, "Copy Selection")
        selection.performActionForItem(at: 0)
        XCTAssertEqual(board.string(forType: .string), "SECRET")
        phrases.performActionForItem(at: 0)
        XCTAssertEqual(board.string(forType: .string), expected.first)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "SECRET")

        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1000h"])
        try await wait(terminal) { $0.mouse_mode }
        XCTAssertNil(try terminal.menu(for: click()))
        XCTAssertNotNil(try terminal.menu(for: click(.option)))
        phrases.items[1].representedObject = "SECRET"
        phrases.performActionForItem(at: 1)
        XCTAssertEqual(board.string(forType: .string), expected.first)
        phrases.items[1].representedObject = ShortcutGuideEntry.terminalStatus.id
        terminal.shutdown()
        XCTAssertNil(try terminal.menu(for: click(.option)))
        phrases.performActionForItem(at: 1)
        XCTAssertEqual(board.string(forType: .string), expected.first)
    }

    @MainActor func testMultipleClicksSelectWordsLinesAndWideCombiningText() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        _ = try terminal.session.call("feed", ["text": "ALPHA BRAVO CHARLIE\r\n中e\u{301} next"])
        try await wait(terminal) { $0.text.contains("BRAVO") }
        func click(row: Int, col: Int, count: Int, flags: NSEvent.ModifierFlags = []) throws {
            let point = terminal.convert(NSPoint(x: 8 + (CGFloat(col) + 0.5) * terminal.cellSize.width,
                                                y: 8 + (CGFloat(row) + 0.5) * terminal.cellSize.height), to: nil)
            terminal.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
        }
        try click(row: 0, col: 8, count: 2)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "BRAVO")
        try click(row: 0, col: 8, count: 3)
        XCTAssertEqual(terminal.accessibilitySelectedText()?.trimmingCharacters(in: .whitespaces), "ALPHA BRAVO CHARLIE")
        try click(row: 1, col: 1, count: 2)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "中e\u{301}")
        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1000h"])
        try await wait(terminal) { $0.mouse_mode }
        try click(row: 0, col: 8, count: 1, flags: .option)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "")
        try click(row: 0, col: 8, count: 2)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "", "program mouse reporting owns the click")
        try click(row: 0, col: 8, count: 2, flags: .option)
        XCTAssertEqual(terminal.accessibilitySelectedText(), "BRAVO")
    }
    @MainActor func testARealPTYReceivesCompleteMouseGesturesWhenOptionChanges() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("akitty-mouse-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = root.appendingPathComponent("reader")
        try """
        #!/usr/bin/python3
        import os, tty
        tty.setraw(0)
        os.write(1, b'\\x1b[?1002h\\x1b[?1006hABCD')
        data = bytearray()
        while len(data) < 4096 and not data.endswith(b'Z'):
            chunk = os.read(0, 4096 - len(data))
            if not chunk:
                break
            data.extend(chunk)
        with open('reports.tmp', 'wb') as output:
            output.write(data)
        os.replace('reports.tmp', 'reports')
        """.write(to: reader, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reader.path)
        var preferences = TerminalPreferences()
        preferences.shell = reader.path; preferences.directory = root.path; preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        let window = NSWindow(contentRect: terminal.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        try await wait(terminal, attempts: 500) { $0.mouse_sgr && $0.mouse_drag && $0.text.contains("ABCD") }

        func event(_ type: NSEvent.EventType, col: Int = 0, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let point = terminal.convert(NSPoint(x: 8 + (CGFloat(col) + 0.5) * terminal.cellSize.width,
                                                y: 8 + terminal.cellSize.height / 2), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        terminal.mouseDown(with: try event(.leftMouseDown, flags: .option))
        terminal.mouseDragged(with: try event(.leftMouseDragged, col: 1))
        terminal.mouseUp(with: try event(.leftMouseUp, col: 1))
        XCTAssertEqual(terminal.accessibilitySelectedText(), "AB")

        terminal.mouseDown(with: try event(.leftMouseDown))
        terminal.mouseDragged(with: try event(.leftMouseDragged, col: 1, flags: .option))
        terminal.mouseUp(with: try event(.leftMouseUp, col: 1, flags: .option))
        terminal.rightMouseDown(with: try event(.rightMouseDown))
        terminal.rightMouseDragged(with: try event(.rightMouseDragged, col: 1))
        terminal.rightMouseUp(with: try event(.rightMouseUp, col: 1))
        terminal.otherMouseDown(with: try event(.otherMouseDown))
        terminal.otherMouseDragged(with: try event(.otherMouseDragged, col: 1))
        terminal.otherMouseUp(with: try event(.otherMouseUp, col: 1))
        terminal.send("Z")
        let result = root.appendingPathComponent("reports")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: result.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8),
            "\u{1b}[<0;1;1M\u{1b}[<32;2;1M\u{1b}[<0;2;1m" +
            "\u{1b}[<2;1;1M\u{1b}[<34;2;1M\u{1b}[<2;2;1m" +
            "\u{1b}[<1;1;1M\u{1b}[<33;2;1M\u{1b}[<1;2;1mZ")
    }
    @MainActor func testDisabledAlternateScrollDoesNotAttemptPTYInput() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        defer { terminal.shutdown() }
        terminal.playAlertSound = {}
        var errors: [String] = []
        terminal.onStatus = { if $0.contains("no PTY") { errors.append($0) } }
        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1049h\u{1b}[?1007l"])
        try await wait(terminal) { $0.alternate && $0.alternate_scroll == false }
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0))
        let wheel = try XCTUnwrap(NSEvent(cgEvent: cg))
        terminal.scrollWheel(with: wheel)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(errors.isEmpty, "mode 1007 off must leave input untouched")
        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1007h"])
        try await wait(terminal) { $0.alternate_scroll == true }
        terminal.scrollWheel(with: wheel)
        for _ in 0..<100 where errors.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(errors.isEmpty, "mode 1007 on must attempt to send cursor keys")
    }
}
