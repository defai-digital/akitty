import XCTest
@testable import AkittyKit

@MainActor final class FocusReportingTests: XCTestCase {
    private func focusTerminal(initialFocus: Bool? = nil) async throws -> TerminalView {
        let terminal = try TerminalView(headless: true, forceSoftware: true)
        if let initialFocus { terminal.currentFocusState = { initialFocus } }
        _ = try terminal.session.call("feed", ["text": "\u{1b}[?1004h"])
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while terminal.snapshot?.focus_reporting != true, ContinuousClock.now < deadline {
            terminal.poll(); try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(terminal.snapshot?.focus_reporting, true)
        return terminal
    }

    func testFirstFocusOutAfterReportingIsEnabledIsNotDropped() async throws {
        let terminal = try await focusTerminal(initialFocus: true)
        defer { terminal.shutdown() }
        var events: [Bool] = []
        terminal.focusReportSink = { events.append($0) }
        terminal.reportFocus(false)
        XCTAssertEqual(events, [false])
    }

    func testInactiveResponderChangesDoNotReportFocusOrDuplicateTransitions() async throws {
        let terminal = try await focusTerminal()
        defer { terminal.shutdown() }
        var events: [Bool] = []
        terminal.focusReportSink = { events.append($0) }

        _ = terminal.becomeFirstResponder()
        XCTAssertEqual(events, [], "a view without a key window must not report focus")
        terminal.reportFocus(true)
        terminal.reportFocus(false)
        XCTAssertEqual(events, [true, false])
        _ = terminal.becomeFirstResponder(); _ = terminal.resignFirstResponder()
        XCTAssertEqual(events, [true, false], "inactive responder changes and duplicate resigns stay silent")
        terminal.reportFocus(true)
        XCTAssertEqual(events, [true, false, true], "a real later focus gain is reported once")
    }
}
