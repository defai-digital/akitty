import AppKit
import XCTest
@testable import AkittyKit

final class WorkspaceTests: XCTestCase {
    func testSSHUsesFixedCommandAndNoForwarding() throws {
        let args = try WorkspaceTarget.sshArguments(host: "dev@workbox")
        XCTAssertEqual(Array(args.suffix(3)), ["--", "dev@workbox", "akitty-workspace relay"])
        for option in ["-T", "-a", "-x", "BatchMode=yes", "StrictHostKeyChecking=yes", "ClearAllForwardings=yes"] {
            XCTAssertTrue(args.contains(option), option)
        }
        for rejected in ["-oProxyCommand=foo", "dev@host\nother", "user@@host", "workbox/remote"] {
            XCTAssertThrowsError(try WorkspaceTarget.sshArguments(host: rejected))
        }
        XCTAssertTrue(WorkspaceTarget.validName("agent-build.2"))
        XCTAssertFalse(WorkspaceTarget.validName("../task"))
    }

    func testTransportRecognizesRelayExitBeforeARequest() async throws {
        let connection = try WorkspaceConnection(host: nil, helper: URL(fileURLWithPath: "/usr/bin/false"))
        for _ in 0..<100 where connection.isConnected {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(connection.isConnected)
    }

    @MainActor private func newWorkspace(reserveUpdateOffer: Bool = false) async throws -> (AkittyApplication, URL, [String: String]) {
        _ = NSApplication.shared
        let binPath = ProcessInfo.processInfo.environment["AKITTY_RUST_LIB_DIR"]
            ?? URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("target/debug").path
        let helper = URL(fileURLWithPath: binPath).appendingPathComponent("akitty-workspace")
        let directory = "/tmp/ak-swift-" + UUID().uuidString
        var environment = ProcessInfo.processInfo.environment
        environment["AKITTY_WORKSPACE_DIR"] = directory
        let testEnv = environment
        let daemon = Process()
        daemon.executableURL = helper
        daemon.arguments = ["serve"]
        daemon.environment = testEnv
        try daemon.run()
        addTeardownBlock {
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            try? FileManager.default.removeItem(atPath: directory)
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: directory + "/session.sock") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let app = AkittyApplication()
        let target = WorkspaceTarget(host: nil, name: "native")
        let first = try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: testEnv)
            try connection.hello()
            _ = try connection.payload(["op": "create", "name": target.name, "shell": "/bin/sh"])
            if reserveUpdateOffer { _ = try connection.payload(["op": "prepare_updates"]) }
            return TerminalSession(workspace: target, connection: connection)
        }.value
        try app.showWorkspaceTerminal(first)
        return (app, helper, testEnv)
    }

    @MainActor func testIdleWorkspaceRefreshesWhenItsShellWritesWithoutLocalInput() async throws {
        let (app, _, environment) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        for _ in 0..<200 where !pane.hasWorkspaceUpdateSource {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pane.hasWorkspaceUpdateSource)
        XCTAssertFalse(pane.hasCoreWakeSource)
        let path = try XCTUnwrap(environment["AKITTY_WORKSPACE_DIR"]) + "/produce"
        pane.send("printf '\\n%s%s\\n' WORK SPACE_READY; while [ ! -f '\(path)' ]; do sleep 0.05; done; printf '\\n%s%s\\n' OUTPUT _ARRIVED\r")
        _ = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("WORKSPACE_READY") } }
        try await Task.sleep(for: .milliseconds(1100))
        try Data().write(to: URL(fileURLWithPath: path))
        // The 15-second data backstop is outside this window. Do not
        // call poll() or send any further input while waiting for the output.
        for _ in 0..<200 {
            if pane.snapshot?.lines.contains(where: { $0.hasPrefix("OUTPUT_ARRIVED") }) == true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The idle workspace did not render its output notification")
    }

    @MainActor func testWorkspaceWithUnavailableUpdateOfferStillPolls() async throws {
        let (app, _, _) = try await newWorkspace(reserveUpdateOffer: true)
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        _ = try await waitForScreen(pane) { _ in true }
        pane.send("sleep 0.5; printf '\\n%s%s\\n' POLL _FALLBACK\r")
        for _ in 0..<200 {
            if pane.snapshot?.lines.contains(where: { $0.hasPrefix("POLL_FALLBACK") }) == true {
                XCTAssertFalse(pane.hasWorkspaceUpdateSource)
                XCTAssertFalse(pane.session.workspaceDisconnected)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Workspace polling did not pick up delayed output")
    }

    @MainActor func testWindowCloseDetachesAndNativePaneReattaches() async throws {
        let (app, helper, testEnv) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        _ = try await waitForScreen(pane) { _ in true }
        pane.send("printf 'workspace-pid=%d\\n' \"$$\"\r")
        let initial = try await waitForScreen(pane) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(initial))
        let first = pane.session
        let target = try XCTUnwrap(first.workspace)
        XCTAssertNil(pane.appEntityIdentifier)
        XCTAssertNil(app.intentWindow(), "a named workspace cannot receive a local Siri or Agent action")
        XCTAssertTrue(try app.terminalEntities().isEmpty)
        XCTAssertTrue(try XCTUnwrap(window.window).delegate?.windowShouldClose?(try XCTUnwrap(window.window)) ?? false)
        window.window?.close()

        let second = try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: testEnv)
            try connection.hello()
            for _ in 0..<100 {
                let entries = try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"]))
                if entries.first?.attached == false { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            _ = try connection.payload(["op": "attach", "name": target.name])
            return TerminalSession(workspace: target, connection: connection)
        }.value
        XCTAssertNotEqual(first.id, second.id)
        try app.showWorkspaceTerminal(second)
        let restored = try XCTUnwrap(app.windows.last)
        defer { restored.window?.close() }
        let restoredPane = try XCTUnwrap(restored.active)
        let restoredScreen = try await waitForScreen(restoredPane) { Self.pid($0) == pid }
        XCTAssertEqual(Self.pid(restoredScreen), pid)

        _ = try await Task.detached { try second.endWorkspace() }.value
        XCTAssertTrue(second.workspaceDisconnected)
    }

    @MainActor func testFindNextWhileInitialSearchIsPending() async throws {
        let (app, _, _) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        _ = try await waitForScreen(pane) { _ in true }
        // Keep the search term out of the echoed command. Latest starts at
        // the second hit, so the immediately queued Next wraps to column 0.
        pane.send("printf '\\nnee%s nee%s\\n' dle dle\r")
        _ = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("needle needle") } }
        window.showFind(pane)
        window.findQuery = "needle"
        window.runSearch("latest")
        window.perform(.findNext)
        let screen = try await waitForScreen(pane) {
            $0.cells.contains { $0.activeSearch && $0.col == 0 } && !window.findStatus.isEmpty
        }
        XCTAssertEqual(window.findStatus, "Wrapped")
        XCTAssertEqual(screen.cells.filter(\.activeSearch).map(\.col), Array(0..<6))
    }

    @MainActor func testBusyWorkspaceAppliesTheLastResizeWhenAQueueSlotOpens() async throws {
        let (app, _, _) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        window.window?.layoutIfNeeded()
        pane.changeFont(-100)
        func columns() -> Int { min(512, max(2, Int((pane.bounds.width - 16) / pane.cellSize.width))) }
        let initial = columns()
        _ = try await waitForScreen(pane) { $0.cols == initial }
        // A snapshot and the input queue can complete in either order.
        // Wait for the initial layout's completion before filling the queue.
        let ready = expectation(description: "initial geometry delivered")
        pane.terminalRequest("find", ["clear": true]) { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
            ready.fulfill()
        }
        await fulfillment(of: [ready], timeout: 5)
        var errors: [String] = []
        pane.onStatus = { if $0.contains("queue is full") { errors.append($0) } }
        // No completions can run on the main actor until this burst has finished.
        let drained = expectation(description: "all admitted workspace requests complete")
        drained.expectedFulfillmentCount = 64
        for _ in 0..<64 {
            pane.terminalRequest("find", ["clear": true]) { result in
                if case .failure(let error) = result { XCTFail(error.localizedDescription) }
                drained.fulfill()
            }
        }
        var overflow = false
        pane.terminalRequest("find", ["clear": true]) { result in
            if case .failure(let error) = result { overflow = error.localizedDescription.contains("queue is full") }
        }
        XCTAssertTrue(overflow, "the input queue must stay bounded")
        pane.changeFont(100)
        pane.changeFont(-6)
        let final = columns()
        XCTAssertNotEqual(initial, final)
        XCTAssertEqual(errors, [])
        await fulfillment(of: [drained], timeout: 5)
        let screen = try await waitForScreen(pane) { $0.cols == final }
        XCTAssertEqual(screen.cols, final)
        pane.send("printf '\\nsize='; /bin/stty size\r")
        let expected = "size=\(screen.rows) \(final)"
        _ = try await waitForScreen(pane) { $0.lines.contains { $0.trimmingCharacters(in: .whitespaces) == expected } }
    }

    @MainActor func testLongDragKeepsFinalWorkspaceSelection() async throws {
        let (app, _, _) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        _ = try await waitForScreen(pane) { _ in true }
        pane.send("printf '\\nselected\\n'\r")
        let screen = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("selected") } }
        let row = try XCTUnwrap(screen.lines.firstIndex { $0.hasPrefix("selected") })
        // Simulate drag events arriving faster than the relay can reply.
        for i in 0..<80 { pane.selectCells(from: (row, 0), to: (row, i % 7)) }
        pane.selectCells(from: (row, 0), to: (row, 7))
        for _ in 0..<200 where pane.accessibilitySelectedText() != "selected" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(pane.accessibilitySelectedText(), "selected")
        _ = try await waitForScreen(pane) { $0.cells.filter(\.selected).map(\.text).joined() == "selected" }
        XCTAssertEqual(pane.accessibilityString(for: pane.accessibilitySelectedTextRange()), "selected")

        // A rejected endpoint, such as one from a wider viewport, must not
        // leave the previous drag available for Copy.
        let rejected = expectation(description: "invalid endpoint rejected")
        pane.onStatus = { if $0.contains("selection outside viewport") { rejected.fulfill() } }
        pane.selectCells(from: (row, 0), to: (row, screen.cols))
        await fulfillment(of: [rejected], timeout: 5)
        XCTAssertEqual(pane.accessibilitySelectedText(), "")
        XCTAssertEqual(pane.accessibilitySelectedTextRange().location, NSNotFound)
        XCTAssertFalse(try XCTUnwrap(pane.snapshot).cells.contains(where: \.selected))

        // A plain click cancels both the outstanding and trailing drag.
        pane.selectCells(from: (row, 0), to: (row, 3))
        pane.selectCells(from: (row, 0), to: (row, 5))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        pane.mouseDown(with: click)
        pane.send("printf '\\ndrag-complete\\n'\r")
        _ = try await waitForScreen(pane) { $0.lines.contains { $0.hasPrefix("drag-complete") } }
        XCTAssertEqual(pane.accessibilitySelectedText(), "")
    }

    private static func pid(_ snapshot: Snapshot) -> Int? {
        snapshot.lines.lazy.compactMap { line -> Int? in
            let text = line.trimmingCharacters(in: .whitespaces)
            let prefix = "workspace-pid="
            return text.hasPrefix(prefix) ? Int(text.dropFirst(prefix.count)) : nil
        }.first
    }

    @MainActor private func waitForScreen(_ pane: TerminalView, until ready: (Snapshot) -> Bool) async throws -> Snapshot {
        for _ in 0..<200 {
            pane.poll()
            if let snapshot = pane.snapshot, ready(snapshot) { return snapshot }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw AkittyError.core("Workspace did not deliver the expected native screen: \(pane.snapshot?.text ?? "no screen")")
    }
}
