import AppKit
import XCTest
@testable import AkittyKit

final class TerminalMouseTests: XCTestCase {
    @MainActor func testMouseDragAndReleaseRequireAPressAcceptedByThePTY() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Akitty mouse \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        preferences.directory = directory.path
        preferences.shellIntegration = false
        let terminal = try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
        defer { terminal.shutdown() }
        try terminal.session.input("printf '\\033[?1002h\\033[?1006h'; /bin/stty raw -echo; : > ready; /bin/cat > captured\r")
        let ready = directory.appendingPathComponent("ready").path
        for _ in 0..<300 where terminal.snapshot?.mouse_mode != true || !FileManager.default.fileExists(atPath: ready) {
            terminal.poll()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready))
        XCTAssertEqual(terminal.snapshot?.mouse_sgr, true)
        XCTAssertEqual(terminal.snapshot?.mouse_drag, true)

        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 12, y: 12), modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        }
        let down = try mouse(.leftMouseDown), drag = try mouse(.leftMouseDragged), up = try mouse(.leftMouseUp)
        let lease = try terminal.session.acquireControl(actor: "agent")
        let blocked = expectation(description: "the mouse press is rejected while the pane is leased")
        terminal.onStatus = { if $0.contains("reclaim control before typing") { blocked.fulfill() } }
        terminal.mouseDown(with: down)
        await fulfillment(of: [blocked], timeout: 2)
        terminal.onStatus = nil
        try terminal.session.releaseControl(lease)
        terminal.mouseDragged(with: drag)
        terminal.mouseUp(with: up)
        terminal.send("first")
        let captured = directory.appendingPathComponent("captured")
        func output() -> String { (try? String(contentsOf: captured, encoding: .utf8)) ?? "" }
        for _ in 0..<200 where !output().hasSuffix("first") { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(output(), "first")

        terminal.mouseDown(with: down)
        terminal.mouseDragged(with: drag)
        terminal.mouseUp(with: up)
        terminal.send("second")
        for _ in 0..<200 where !output().hasSuffix("second") { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(output().hasPrefix("first\u{1b}[<0;"))
        XCTAssertTrue(output().contains("M\u{1b}[<32;"))
        XCTAssertTrue(output().contains("M\u{1b}[<0;"))
        XCTAssertTrue(output().hasSuffix("msecond"))
    }
}
