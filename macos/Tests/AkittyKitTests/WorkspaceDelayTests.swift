import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func testDisconnectBeforeTheFirstScreenDoesNotOfferAReadOnlyCopy() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let group = try await client.open(.init(host: nil, name: "early"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        let session = try XCTUnwrap(group.sessions.first)
        let view = try TerminalView(forceSoftware: true, workspaceSession: session)
        defer { view.shutdown() }
        var status: PaneStatus?
        view.onPaneStatus = { status = $0 }
        try XCTUnwrap(session.workspacePane?.attachment).disconnect()
        view.poll()
        XCTAssertNil(view.snapshot)
        XCTAssertEqual(view.workspaceDisplayState, .disconnected)
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace early, Disconnected · No screen")
        XCTAssertEqual(view.accessibilityHelp(), "No screen was received before disconnecting.")
        XCTAssertEqual(status?.display, "Disconnected · No screen")
        XCTAssertEqual(view.accessibilitySelectedText(), "")
        view.send("exit\r")
        XCTAssertEqual(view.inputCount, 0)
    }

    @MainActor func testDelayedFirstScreenNeverClaimsThatTypingIsAvailable() async throws {
        let daemon = Process()
        let (helper, env) = try await privateWorkspaceHelper(daemon: daemon)
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "first"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the test daemon") }
        var paused = true
        defer { if paused { _ = daemon.resume() } }
        let owner = try app.showWorkspaceTerminal(group)
        let view = try XCTUnwrap(owner.active)
        let bar = try XCTUnwrap(owner.workspaceBar)
        try await Task.sleep(for: .milliseconds(2400))
        XCTAssertNil(view.snapshot)
        XCTAssertEqual(view.workspaceDisplayState, .connecting)
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace first, Connecting")
        XCTAssertTrue(view.accessibilityHelp()?.contains("Input unavailable") == true)
        XCTAssertTrue(bar.status.stringValue.contains("Input unavailable"))
        XCTAssertNotEqual(bar.status.toolTip, WorkspaceDisplayState.delayedInput)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("drop", forType: .string)
        XCTAssertFalse(view.acceptDrop(from: board))
        let range = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("準備", selectedRange: range, replacementRange: range)
        XCTAssertFalse(view.hasMarkedText())
        view.paste("no\npaste")
        XCTAssertNil(owner.window?.attachedSheet)
        view.send("exit\r")
        XCTAssertEqual(view.inputCount, 0)
        view.applySnapshot(.failure(AkittyError.core("No complete first screen")))
        XCTAssertEqual(view.workspaceDisplayState, .connecting)
        guard daemon.resume() else { throw AkittyError.core("Could not resume the test daemon") }
        paused = false
        try await waitForLayout(owner, count: 1)
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace first")
        view.setMarkedText("輸入", selectedRange: range, replacementRange: range)
        XCTAssertTrue(view.hasMarkedText())
        view.unmarkText()
        view.send("exit 7\r")
        let final = try await waitForScreen(view) { $0.exited }
        XCTAssertEqual(final.exit_code, 7)
        view.applySnapshot(.failure(AkittyError.core("No final update")))
        XCTAssertEqual(view.workspaceDisplayState, .exited)
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace first, Exited")
        XCTAssertEqual(view.accessibilityHelp(), "Exit code 7.")
        XCTAssertEqual(bar.status.stringValue, "Exited (7)")
        let session = view.session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
    }

    @MainActor func testSlowWorkspaceReportsStaleScreensAndRecoversOnTheSameWriter() async throws {
        let daemon = Process()
        let (helper, env) = try await privateWorkspaceHelper(daemon: daemon)
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let root = try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"])
        let group = try await client.open(.init(host: nil, name: "delayed"), create: true, directory: root,
                                          instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 3)
        let views = owner.panes.map(\.terminal)
        let input = try XCTUnwrap(owner.active)
        input.send("printf '\\nBEFORE-%s\\n' \"$$\"\r")
        let before = try await waitForScreen(input) { $0.lines.contains { $0.hasPrefix("BEFORE-") } }
        let line = try XCTUnwrap(before.lines.first { $0.hasPrefix("BEFORE-") })
        let pid = try XCTUnwrap(Int(line.dropFirst(7).prefix { $0.isNumber }))
        for _ in 0..<150 where !views.allSatisfy(\.hasWorkspaceUpdateSource) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(views.allSatisfy(\.hasWorkspaceUpdateSource))
        let phone = RemoteControlController(candidates: { views }, makeTunnel: { WorkspacePhoneTunnel() },
                                            assets: { _ in Data("page".utf8) })
        defer { phone.stop() }
        phone.start(for: input, anchor: nil)
        XCTAssertTrue(phone.isSharing(input))
        // Suspend only the dedicated helper. The PTYs and data socket stay open.
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the test daemon") }
        var paused = true
        defer { if paused { _ = daemon.resume() } }
        // The wake observer asks for every tab, including hidden panes.
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(views.contains { $0.workspaceDisplayState == .stale })
        let start = ContinuousClock.now
        owner.selectTab(at: 1)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        XCTAssertEqual(owner.active?.session.workspacePane?.id, 3)
        for _ in 0..<58 {
            if views.allSatisfy({ $0.workspaceDisplayState == .stale }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(views.filter { $0.workspaceDisplayState == .stale }.count, 3)
        XCTAssertTrue(views.allSatisfy { !$0.workspaceDisconnectReported })
        XCTAssertFalse(phone.isSharing(input))
        XCTAssertEqual(input.sendFromPhone("exit\r", paste: false), .unavailable)
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertEqual(bar.status.stringValue, "Stale screen · Input may lag")
        XCTAssertEqual(bar.status.toolTip, WorkspaceDisplayState.delayedInput)
        XCTAssertTrue(owner.panes.allSatisfy { $0.status.stringValue == "Stale screen" })
        XCTAssertTrue(bar.detach.isEnabled)
        XCTAssertEqual(WorkspaceDiagnostics(window: owner)?.displayStates["stale"], 3)
        XCTAssertEqual(WorkspaceDiagnostics(window: owner)?.totals.snapshotFailures, 0)
        XCTAssertTrue(input.snapshot?.text.contains("BEFORE-\(pid)") == true)
        owner.selectTab(at: 0)
        // A slow snapshot does not revoke the input queue. Exercise typing,
        // paste and a final Return across the delay in the original shell.
        let typed = ContinuousClock.now
        input.send("printf 'a%s-字' \"$$\" >> sequence\r")
        input.send("printf '界%s' \"$$\" >> sequence", paste: true)
        input.send("\r")
        XCTAssertLessThan(typed.duration(to: .now), .milliseconds(500))
        guard daemon.resume() else { throw AkittyError.core("Could not resume the test daemon") }
        paused = false
        for _ in 0..<100 {
            if views.allSatisfy({ $0.workspaceDisplayState == .notifications }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(views.allSatisfy { $0.workspaceDisplayState == .notifications })
        XCTAssertTrue(input.canShareWithPhone)
        XCTAssertFalse(phone.isSharing(input), "Recovery needs an explicit share")
        XCTAssertFalse(owner.panes.contains { $0.status.stringValue.contains("Stale screen") })
        XCTAssertFalse(bar.status.stringValue.contains("Stale"))
        XCTAssertNotEqual(bar.status.toolTip, WorkspaceDisplayState.delayedInput)
        input.send("printf '\\nAFTER-%s\\n' \"$$\"\r")
        _ = try await waitForScreen(input) { $0.text.contains("AFTER-\(pid)") }
        let sequence = try Data(contentsOf: URL(fileURLWithPath: root + "/sequence"))
        let typedBytes = Data("a\(pid)-字".utf8)
        XCTAssertEqual(sequence.prefix(typedBytes.count), typedBytes, "Typed input changed while the workspace was stalled")
        XCTAssertEqual(sequence.dropFirst(typedBytes.count), Data("界\(pid)".utf8), "Pasted input was lost, reordered or duplicated")
        let session = input.session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
    }

    @MainActor func testIdleWorkspaceStaysLiveButLosingASlowWriterRetiresTheWarning() async throws {
        let daemon = Process()
        let (helper, env) = try await privateWorkspaceHelper(daemon: daemon)
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let group = try await client.open(.init(host: nil, name: "quiet"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        let owner = try app.showWorkspaceTerminal(group)
        try await waitForLayout(owner, count: 1)
        let view = try XCTUnwrap(owner.active)
        let bar = try XCTUnwrap(owner.workspaceBar)
        view.send("printf '\\n%s%s\\n' STILL _HERE\r")
        _ = try await waitForScreen(view) { $0.text.contains("STILL_HERE") }
        try await Task.sleep(for: .milliseconds(2300))
        XCTAssertEqual(view.workspaceDisplayState, .notifications)
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the test daemon") }
        var paused = true
        defer { if paused { _ = daemon.resume() } }
        view.poll()
        for _ in 0..<64 where view.workspaceDisplayState != .stale {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(view.workspaceDisplayState, .stale)
        daemon.terminate()
        guard daemon.resume() else { throw AkittyError.core("Could not resume the test daemon") }
        paused = false
        for _ in 0..<150 where !view.workspaceDisconnectReported {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(view.workspaceDisplayState, .disconnected)
        XCTAssertEqual(bar.status.stringValue, "Disconnected · Last screen")
        XCTAssertNotEqual(bar.status.toolTip, WorkspaceDisplayState.delayedInput)
        XCTAssertEqual(bar.detach.title, "Close")
        XCTAssertTrue(bar.lastScreen.isEnabled)
        XCTAssertTrue(view.snapshot?.text.contains("STILL_HERE") == true)
        let count = view.inputCount
        view.send("another key")
        XCTAssertEqual(view.inputCount, count)
    }
}

/// A failed Remote Control share keeps its Retry panel when the next pane has no workspace screen yet.
extension WorkspaceTests {
    @MainActor func testRemoteControlRefusesAnUnreadyWorkspaceWithoutDiscardingAFailedShare() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let group = try await client.open(.init(host: nil, name: "remote"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        let workspace = try TerminalView(forceSoftware: true, workspaceSession: try XCTUnwrap(group.sessions.first))
        let ordinary = try TerminalView(headless: true, forceSoftware: true)
        // Missing phone assets fail the share at once, without a tunnel.
        let controller = RemoteControlController(candidates: { [ordinary] }, assets: { _ in nil })
        defer { controller.stop(); ordinary.shutdown(); workspace.shutdown() }
        var alerts = 0
        controller.presentWorkspaceAlert = { _ in alerts += 1 }
        controller.start(for: ordinary, anchor: nil)
        let failed = try XCTUnwrap(controller.shares.first)
        XCTAssertFalse(controller.isActive)
        XCTAssertTrue(controller.isPanelVisible)

        controller.start(for: workspace, anchor: nil)
        XCTAssertEqual(alerts, 1)
        XCTAssertTrue(controller.shares.first === failed)
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(failed.hasPanes, "Retry still has its pane")
    }
}

final class WorkspacePhoneTunnel: RemoteTunnel {
    func start(port: UInt16, ready: @escaping (Result<URL, Error>) -> Void, exited: @escaping (RemoteTunnelError) -> Void) {}
    func stop() {}
    func stopForTermination() {}
}

extension WorkspaceTests {
    @MainActor func testPhoneRejectsAnSSHLabelOnALocalWriter() async throws {
        let (app, _, _) = try await newWorkspace(displayHost: "user@private.example")
        defer { app.windows.forEach { $0.window?.close() } }
        let view = try XCTUnwrap(app.windows.last?.active)
        _ = try await waitForScreen(view) { !$0.exited }
        XCTAssertFalse(view.canShareWithPhone)
        XCTAssertEqual(view.sendFromPhone("exit", paste: true), .unavailable)
    }

    @MainActor func testSharingEndsOnShellExitWithoutRetiringSiblingWriters() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let group = try await client.open(.init(host: nil, name: "phone"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init(), starter: .three)
        defer { group.discard() }
        let first = try TerminalView(forceSoftware: true, workspaceSession: group.sessions[0])
        let sibling = try TerminalView(forceSoftware: true, workspaceSession: group.sessions[1])
        let phone = RemoteControlController(candidates: { [first, sibling] },
                                            makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop(); first.shutdown(); sibling.shutdown() }
        for terminal in [first, sibling] { _ = try await waitForScreen(terminal) { !$0.exited } }
        phone.start(for: first, anchor: nil)
        phone.add(sibling, anchor: nil)
        XCTAssertEqual(phone.sharedPaneCount, 2)
        XCTAssertEqual(first.sendFromPhone("exit\r", paste: false), .sent)
        _ = try await waitForScreen(first) { $0.exited }
        XCTAssertFalse(first.canShareWithPhone)
        XCTAssertNil(first.onRemoteSnapshot)
        XCTAssertFalse(phone.isSharing(first))
        XCTAssertTrue(phone.isSharing(sibling))
        XCTAssertTrue(sibling.canShareWithPhone)
        XCTAssertEqual(phone.sharedPaneCount, 1)
    }

    @MainActor func testPhoneSharesOnlyLiveLocalWorkspacePanesAndReleasesLostWriter() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let group = try await client.open(.init(host: nil, name: "phone"), create: true, directory: nil,
                                          instance: nil, allowRequests: false, preferences: .init())
        let session = try XCTUnwrap(group.sessions.first)
        let workspace = try TerminalView(forceSoftware: true, workspaceSession: session)
        let ordinary = try TerminalView(headless: true, forceSoftware: true)
        let controller = RemoteControlController(candidates: { [ordinary, workspace] },
                                                 makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { controller.stop(); ordinary.shutdown(); workspace.shutdown() }
        XCTAssertFalse(workspace.canShareWithPhone)
        _ = try await waitForScreen(workspace) { !$0.exited }
        XCTAssertTrue(workspace.canShareWithPhone)
        controller.start(for: workspace, anchor: nil)
        XCTAssertTrue(controller.isSharing(workspace))
        XCTAssertFalse(controller.canStartAnother(workspace))
        XCTAssertEqual(workspace.sendFromPhone("printf 'phone-%s\\n' alive\r", paste: false), .sent)
        _ = try await waitForScreen(workspace) { $0.lines.contains { $0.contains("phone-alive") } }
        let history = await withCheckedContinuation { continuation in
            workspace.phoneHistory { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(history?.contains("phone-alive") == true)
        controller.stop()
        XCTAssertNil(workspace.onRemoteSnapshot)
        XCTAssertFalse(session.workspaceDisconnected)
        controller.start(for: ordinary, anchor: nil)
        controller.add(workspace, anchor: nil)
        XCTAssertEqual(controller.sharedPaneCount, 2)
        try XCTUnwrap(session.workspacePane?.attachment).disconnect()
        XCTAssertEqual(workspace.sendFromPhone("exit\r", paste: false), .unavailable)
        workspace.poll()
        XCTAssertFalse(controller.isSharing(workspace))
        XCTAssertTrue(controller.isSharing(ordinary))
        XCTAssertFalse(controller.canAdd(workspace))
        XCTAssertNil(workspace.onRemoteSnapshot)
    }
}
