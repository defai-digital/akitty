import AppKit
import XCTest
@testable import AkittyKit

final class SleepWakeTests: XCTestCase {
    @MainActor func testManualSystemSleepWakePreservesSession() async throws {
        guard ProcessInfo.processInfo.environment["AKITTY_SLEEP_WAKE_MANUAL"] == "1" else {
            throw XCTSkip("set AKITTY_SLEEP_WAKE_MANUAL=1 for the interactive sleep check")
        }
        try await checkSleepWake(self, physical: true)
    }

    func testShellReplyRequiresOneCompleteLineAndCannotMatchCommandEcho() {
        let key = WakeMarker()
        let line = "WA\(key.nonce):1234!"
        XCTAssertFalse(key.command(after: false).contains(line))
        XCTAssertFalse(key.command(after: true).contains(key.nonce))
        XCTAssertEqual(key.pid([key.command(after: false), line + "   "], after: false), 1234)
        for invalid in [[line, line], ["x" + line], [line + "x"], [String(line.dropLast())],
                        ["WA\(key.nonce):0!"], ["WA\(key.nonce):999999999999!"], [key.command(after: false)]] {
            XCTAssertNil(key.pid(invalid, after: false))
        }
        XCTAssertNil(key.pid([line], after: true))
    }

    func testManualWakeRequiresElapsedSleepWithinTheTestWindow() throws {
        XCTAssertEqual(try measuredSleep(total: .seconds(900), awake: .seconds(899)), .seconds(1))
        XCTAssertThrowsError(try measuredSleep(total: .seconds(10), awake: .seconds(10)))
        XCTAssertThrowsError(try measuredSleep(total: .seconds(10), awake: .milliseconds(9001)))
        XCTAssertThrowsError(try measuredSleep(total: .seconds(901), awake: .seconds(5)))
    }

    @MainActor func testReversedOrMissingSleepEventsCannotQualifyAWake() async {
        let center = NotificationCenter()
        let reversed = WakeEvents(center: center)
        center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        let outOfOrder = await reversed.wait(timeout: 1)
        XCTAssertEqual(outOfOrder, .incorrectOrder)
        let missing = WakeEvents(center: center)
        center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        let noWake = await missing.wait(timeout: 0.05)
        XCTAssertEqual(noWake, .timedOut)
    }
}

extension WorkspaceTests {
    @MainActor func testSimulatedWakeKeepsThreeWorkspaceShellsAndAnOrdinaryTerminal() async throws {
        try await checkSleepWake(self, physical: false)
    }
}

/// Keep a value only in the original shell. A command echo has neither a complete
/// answer nor the PID, and the post-wake input never supplies the value again.
private struct WakeMarker {
    let nonce = String(UUID().uuidString.prefix(8))
    func command(after: Bool) -> String {
        let setup = after ? "" : "akitty_wake=\(nonce); "
        return setup + "printf '\\nW\(after ? "B" : "A")%s:%d!\\n' \"$akitty_wake\" \"$$\"\r"
    }
    func pid(_ lines: [String], after: Bool) -> Int32? {
        let prefix = "W\(after ? "B" : "A")\(nonce):"
        let replies = lines.filter { $0.hasPrefix(prefix) }
        guard replies.count == 1, let row = replies.first else { return nil }
        let digits = row.dropFirst(prefix.count).prefix { $0.isASCII && $0.isNumber }
        guard let pid = Int32(digits), pid > 1, digits == String(pid) else { return nil }
        let suffix = row.dropFirst(prefix.count + digits.count)
        return suffix.first == "!" && suffix.dropFirst().allSatisfy { $0 == " " } ? pid : nil
    }
}

private func measuredSleep(total: Duration, awake: Duration) throws -> Duration {
    guard total <= .seconds(900) else { throw AkittyError.core("The sleep check exceeded 15 minutes.") }
    let suspended = total - awake
    guard suspended >= .seconds(1) else { throw AkittyError.core("No measurable system sleep.") }
    return suspended
}

@MainActor private final class WakeEvents {
    let sleep: XCTNSNotificationExpectation
    let wake: XCTNSNotificationExpectation
    let panes: [TerminalView]
    var beforeSleep: [WorkspaceCounters]?
    init(center: NotificationCenter, panes: [TerminalView] = []) {
        self.panes = panes
        sleep = XCTNSNotificationExpectation(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared, notificationCenter: center)
        wake = XCTNSNotificationExpectation(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared, notificationCenter: center)
    }
    func wait(timeout: TimeInterval) async -> XCTWaiter.Result {
        await XCTWaiter.fulfillment(of: [sleep, wake], timeout: timeout, enforceOrder: true)
    }
}

@MainActor private func waitForWake(physical: Bool, panes: [TerminalView]) async throws -> [WorkspaceCounters] {
    let workspace = NSWorkspace.shared
    let center = workspace.notificationCenter
    let events = WakeEvents(center: center, panes: panes)
    // Capture at sleep, not when the operator was first asked to put the Mac
    // to sleep. The regular 15-second timer can tick between the two.
    let observer = center.addObserver(forName: NSWorkspace.willSleepNotification, object: workspace, queue: .main) { _ in
        MainActor.assumeIsolated { events.beforeSleep = events.panes.map(\.workspaceCounters) }
    }
    defer { center.removeObserver(observer) }
    let awakeStart = SuspendingClock.now, totalStart = ContinuousClock.now
    if physical {
        FileHandle.standardError.write(Data("Four test shells ready. Sleep the Mac now and wake it within 15 minutes.\n".utf8))
    } else {
        try await WorkspaceTests.waitForIdleWakePanes(panes)
        center.post(name: NSWorkspace.willSleepNotification, object: workspace)
        var starts = Array(repeating: 0, count: panes.count)
        for (index, pane) in panes.enumerated() {
            pane.onNativeFrameEvent = { if case .snapshotStarted = $0 { starts[index] += 1 } }
        }
        defer { panes.forEach { $0.onNativeFrameEvent = nil } }
        center.post(name: NSWorkspace.didWakeNotification, object: workspace)
        // Require a synchronous poll in the real app observer, including the
        // hidden tab. Later shell output and timer ticks cannot satisfy this.
        XCTAssertEqual(starts, Array(repeating: 1, count: panes.count))
    }
    let result = await events.wait(timeout: physical ? 900 : 5)
    guard result == .completed, let counts = events.beforeSleep else {
        throw AkittyError.core("Expected sleep followed by wake, got \(result).")
    }
    if physical {
        // Measure awake time around the total interval so scheduling pauses
        // between clock reads can only reduce the estimated suspension.
        let elapsed = totalStart.duration(to: .now)
        let suspended = try measuredSleep(total: elapsed, awake: awakeStart.duration(to: .now))
        print("Observed ordered system notifications with \(suspended) asleep.")
    }
    return counts
}

@MainActor private func checkSleepWake(_ test: XCTestCase, physical: Bool) async throws {
    let (helper, env) = try await WorkspaceTests.privateWorkspaceHelper(for: test)
    let client = WorkspaceClient(helper: helper, environment: env)
    let app = AkittyApplication(workspaceClient: client)
    defer { app.windows.forEach { $0.window?.close() } }
    var prefs = TerminalPreferences()
    prefs.shell = "/bin/sh"; prefs.shellIntegration = false; prefs.folderHistory = false
    prefs.directory = try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"])
    // The ordinary backend normally starts a login shell. Avoid reading a personal
    // profile or leaving the test input in the user's shell history.
    let script = URL(fileURLWithPath: prefs.directory).appendingPathComponent("ordinary")
    let launch = """
        #!/bin/sh
        exec /usr/bin/env -i HOME="$PWD" PATH=/usr/bin:/bin TERM=xterm-256color HISTFILE=/dev/null /bin/sh -i

        """
    try Data(launch.utf8).write(to: script, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    var plain = prefs
    plain.shell = script.path
    let ordinary = try TerminalView(headless: false, forceSoftware: false, forceShaderFailure: false, initial: plain)
    let window = NSWindow(contentRect: ordinary.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = ordinary
    defer { ordinary.shutdown(); window.close() }

    let group = try await client.open(.init(host: nil, name: "wake"), create: true, directory: prefs.directory,
                                      instance: nil, allowRequests: false, preferences: prefs, starter: .three)
    let owner = try app.mountWorkspace(group)
    let panes = owner.panes.map(\.terminal)
    let all = [ordinary] + panes
    let markers = all.map { _ in WakeMarker() }
    func waitFor(_ description: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw AkittyError.core("Wake check timed out waiting for \(description).") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    func probe(after: Bool) async throws -> [Int32] {
        for (view, marker) in zip(all, markers) { view.send(marker.command(after: after)) }
        var replies: [Int32] = []
        try await waitFor(after ? "fresh replies after wake" : "initial shell replies") {
            replies = zip(all, markers).compactMap { view, marker in marker.pid(view.snapshot?.lines ?? [], after: after) }
            return replies.count == all.count
        }
        return replies
    }

    XCTAssertEqual(panes.count, 3)
    try await waitFor("initial screens") {
        !owner.workspaceEditing && all.allSatisfy { $0.snapshot != nil } && panes.allSatisfy(\.hasWorkspaceUpdateSource)
    }
    let layout = try XCTUnwrap(owner.workspaceLayout())
    XCTAssertEqual(layout.tabs.map(\.panes.count), [2, 1])
    let identity = try XCTUnwrap(panes.first?.session.workspacePane?.attachment.workspaceID)
    let before = try await probe(after: false)
    XCTAssertEqual(Set(before).count, 4)
    let software = all.map(\.health.usesSoftware)
    let hidden = panes.map { $0.window == nil }
    XCTAssertTrue(hidden.contains(true))
    let counts = try await waitForWake(physical: physical, panes: panes)
    try await waitFor("updates in both tabs") {
        zip(panes, counts).allSatisfy { $0.hasWorkspaceUpdateSource && $0.workspaceCounters.snapshotReplies > $1.snapshotReplies }
    }
    for (pane, count) in zip(panes, counts) {
        XCTAssertEqual(pane.workspaceCounters.snapshotFailures, count.snapshotFailures)
        if !physical { XCTAssertEqual(pane.workspaceCounters.timerTicks, count.timerTicks) }
    }
    let after = try await probe(after: true)
    XCTAssertEqual(after, before)
    XCTAssertEqual(owner.workspaceLayout(), layout)
    XCTAssertEqual(owner.panes.map(\.terminal), panes)
    XCTAssertEqual(panes.map { $0.window == nil }, hidden)
    XCTAssertEqual(all.map(\.health.usesSoftware), software)
    XCTAssertTrue(all.allSatisfy { !$0.isShutdown })
    for view in panes {
        XCTAssertEqual(view.session.workspacePane?.attachment.workspaceID, identity)
        XCTAssertFalse(view.session.acceptsLocalAgentRequests)
        XCTAssertEqual(view.workspaceDisplayState, .notifications)
    }
    let session = try XCTUnwrap(panes.first?.session)
    let warning = try await Task.detached { try session.endWorkspace() }.value
    XCTAssertNil(warning)
}
