import AppKit
import XCTest
@testable import AkittyKit

// Regression: workspace requests must complete with an error after the phone
// borrow is revoked, and must release their queue slot.

@MainActor
final class WorkspaceQueueReproTests: XCTestCase {
    private func makeBorrowingView() async throws -> (view: TerminalView, connection: WorkspaceConnection) {
        let (helper, env) = try await WorkspaceTests.privateWorkspaceHelper(for: self)
        let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
        _ = try await Task.detached {
            try connection.payload(["op": "create", "name": "legacy", "shell": "/bin/sh"])
        }.value
        let session = TerminalSession(workspace: .init(host: nil, name: "legacy"), connection: connection)
        let json = """
        {
          "changed": true,
          "revision": 1,
          "cols": 4,
          "rows": 1,
          "title": "borrowed",
          "cells": [[0, 0, "A", 1122867, 4478310, 0]],
          "lines": ["A   "],
          "cursor": {"row": 0, "col": 1, "visible": true},
          "bracketed_paste": false,
          "app_cursor": false,
          "mouse_mode": false,
          "mouse_sgr": false,
          "mouse_drag": false,
          "mouse_motion": false,
          "focus_reporting": false,
          "alternate": false,
          "offset": 0,
          "history": 0,
          "clipboard": [],
          "exited": false
        }
        """
        let screen = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        let view = TerminalView(borrowing: session, screen: screen, preferences: TerminalPreferences())
        return (view, connection)
    }

    func testWorkspaceRequestCompletesWhileBorrowIsActive() async throws {
        let (view, connection) = try await makeBorrowingView()
        defer { view.shutdown(); connection.disconnect() }
        let done = expectation(description: "workspace request completes")
        view.terminalRequest("snapshot", [:]) { _ in done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
    }

    func testWorkspaceRequestCompletesAfterTheViewIsReleased() async throws {
        let borrowed = try await makeBorrowingView()
        var view: TerminalView? = borrowed.view
        let connection = borrowed.connection
        defer { connection.disconnect() }
        view?.shutdown()
        let box = RequestFired()
        view?.terminalRequest("snapshot", [:]) { _ in box.value = true }
        view = nil
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertTrue(box.value)
    }

    func testWorkspaceRequestAfterBorrowRevokeCompletesWithError() async throws {
        let (view, connection) = try await makeBorrowingView()
        defer { view.shutdown(); connection.disconnect() }
        view.shutdown()
        XCTAssertTrue(view.isShutdown)
        let box = RequestFired()
        view.terminalRequest("snapshot", [:]) { result in
            if case .success = result { XCTFail("a revoked borrow must fail the request") }
            box.value = true
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertTrue(box.value, "a revoked workspace request must resolve with an error")
    }
}

private final class RequestFired: @unchecked Sendable {
    var value = false
}
