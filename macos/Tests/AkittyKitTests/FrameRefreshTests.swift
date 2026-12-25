import AppKit
import XCTest
@testable import AkittyKit

@MainActor final class FrameRefreshTests: XCTestCase {
    private final class Job {
        let deadline: Double, operation: () -> Void
        var cancelled = false
        init(_ deadline: Double, _ operation: @escaping () -> Void) { self.deadline = deadline; self.operation = operation }
    }
    private final class Clock {
        var time = 0.0, interval = 1.0 / 30
        var jobs: [Job] = []
        func schedule(_ delay: TimeInterval, _ operation: @escaping () -> Void) -> (() -> Void) {
            let job = Job(time + delay, operation); jobs.append(job)
            return { job.cancelled = true }
        }
        func advance(to time: Double) {
            self.time = time
            var count = 0
            while let job = jobs.first(where: { !$0.cancelled && $0.deadline <= time }), count < 100 {
                job.cancelled = true; job.operation(); count += 1
            }
            XCTAssertLessThan(count, 100, "refresh callback rescheduled endlessly")
        }
    }
    func testBurstKeepsOnlyOneDeadlineAndDeliversTheFinalStateWithoutAnotherWake() {
        let clock = Clock()
        var model = 0, observed: [Int] = []
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, schedule: clock.schedule, perform: { observed.append(model) })
        refresh.request()
        clock.time = 0.01
        for value in 1...300 { model = value; refresh.request() }
        XCTAssertEqual(observed, [0])
        XCTAssertTrue(refresh.hasPendingRefresh)
        XCTAssertEqual(clock.jobs.filter { !$0.cancelled }.count, 1)
        clock.advance(to: 0.034)
        XCTAssertEqual(observed, [0, 300], "the last change needs no later wake")
        XCTAssertFalse(refresh.hasPendingRefresh)
        clock.advance(to: 1)
        XCTAssertEqual(observed, [0, 300], "an idle pane must not keep rescheduling")
    }
    func testFocusGainCancelsTheOldDeadlineAndLateCallbacksCannotReplaceNewWork() {
        let clock = Clock()
        var calls = 0
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, schedule: clock.schedule, perform: { calls += 1 })
        refresh.request(); clock.time = 0.01; refresh.request()
        let old = clock.jobs[0]
        clock.interval = 0; refresh.request(); refresh.request()
        XCTAssertEqual(calls, 3, "focused requests are immediate")
        XCTAssertFalse(refresh.hasPendingRefresh)
        clock.interval = 1.0 / 30; refresh.request()
        old.operation()
        XCTAssertEqual(clock.jobs.filter { !$0.cancelled }.count, 1)
        clock.advance(to: 0.05)
        XCTAssertEqual(calls, 4)
    }
    func testVisibilityRestoreBringsThePendingDeadlineForward() {
        let clock = Clock(); clock.interval = 0.25
        var calls = 0
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, schedule: clock.schedule, perform: { calls += 1 })
        refresh.request(); clock.time = 0.01; refresh.request()
        clock.interval = 1.0 / 30; refresh.request()
        clock.advance(to: 0.04)
        XCTAssertEqual(calls, 2, "a hidden-pane deadline must not delay the newly visible pane")
    }
    func testHidingBeforeADeadlineRechecksTheNewCadence() {
        let clock = Clock()
        var calls = 0
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, schedule: clock.schedule, perform: { calls += 1 })
        refresh.request(); clock.time = 0.01; refresh.request()
        clock.interval = 0.25
        clock.advance(to: 0.04); XCTAssertEqual(calls, 1)
        clock.advance(to: 0.26); XCTAssertEqual(calls, 2)
    }
    func testPanesAtTheSharedCadenceRefreshTogetherWithoutLosingTheirRate() {
        let clock = Clock(), interval = clock.interval
        clock.time = 1000.004
        var refreshed: [[Double]] = [[], []]
        let panes = (0..<2).map { pane in
            FrameRefresh(now: { clock.time }, interval: { clock.interval }, sharedInterval: interval, schedule: clock.schedule,
                         perform: { refreshed[pane].append(clock.time) })
        }
        panes[0].request(); clock.time += 0.011; panes[1].request()
        XCTAssertEqual(refreshed.map(\.count), [1, 1], "the first change after a pause is never held back")
        // Both panes keep changing for a second, and every callback runs up to 3 ms late.
        let start = clock.time
        for step in 1...1000 {
            clock.time = start + Double(step) / 1000
            for pane in panes { pane.request() }
            if step % 4 == 0 { clock.advance(to: clock.time) }
        }
        XCTAssertEqual(Array(refreshed[0].dropFirst()), Array(refreshed[1].dropFirst()), "the panes did not settle on the same moments")
        for times in refreshed {
            XCTAssertTrue((29...32).contains(times.count), "\(times.count) refreshes in a second")
            for (earlier, later) in zip(times, times.dropFirst()) {
                XCTAssertGreaterThan(later - earlier, interval * 0.5 - 0.001)
                XCTAssertLessThan(later - earlier, interval * 1.5 + 0.005)
            }
        }
    }
    func testOnlyTheSharedCadenceIsAligned() {
        let clock = Clock(); clock.time = 1000.01; clock.interval = 0.25
        var calls = 0
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, sharedInterval: 1.0 / 30, schedule: clock.schedule, perform: { calls += 1 })
        refresh.request(); refresh.request()
        XCTAssertEqual(clock.jobs.last?.deadline ?? 0, 1000.26, accuracy: 0.0001, "a hidden pane keeps its own deadline")
        clock.interval = 0; refresh.request()
        XCTAssertEqual(calls, 2, "a focused pane never waits for the others")
        XCTAssertFalse(refresh.hasPendingRefresh)
    }
    func testShutdownRejectsScheduledAndFutureRequests() {
        let clock = Clock()
        var calls = 0
        let refresh = FrameRefresh(now: { clock.time }, interval: { clock.interval }, schedule: clock.schedule, perform: { calls += 1 })
        refresh.request(); clock.time = 0.01; refresh.request()
        let old = clock.jobs[0]
        refresh.invalidate(); old.operation(); refresh.request(); clock.advance(to: 1)
        XCTAssertFalse(refresh.hasPendingRefresh)
        XCTAssertEqual(calls, 1)
    }
    func testUnfocusedTailSnapshotKeepsTitleAndBellAndStopsAfterShutdown() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: TerminalPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        try await Task.sleep(nanoseconds: 150_000_000)
        var titles: [String] = [], bells = 0, polls = 0
        terminal.onTitle = { titles.append($0) }; terminal.onBell = { bells += 1 }
        terminal.onNativeFrameEvent = { if case .snapshotStarted = $0 { polls += 1 } }
        for value in 0..<40 {
            _ = try terminal.session.call("feed", ["text": "\u{1b}[Hupdate \(value)"])
            terminal.requestAutomaticRefresh()
        }
        _ = try terminal.session.call("feed", ["text": "\u{1b}]2;final-tail\u{7}\r\nTAIL_MARKER\u{7}"])
        terminal.requestAutomaticRefresh()
        let deadline = Date().addingTimeInterval(1)
        while (terminal.snapshot?.text.contains("TAIL_MARKER") != true || !titles.contains("final-tail") || bells != 1), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(terminal.snapshot?.text.contains("TAIL_MARKER") == true)
        XCTAssertTrue(titles.contains("final-tail")); XCTAssertEqual(bells, 1)
        terminal.requestAutomaticRefresh(); terminal.shutdown()
        let beforeShutdown = polls
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(polls, beforeShutdown, "late deadlines must not poll a closed session")
    }
    private func livePane() throws -> TerminalView {
        _ = NSApplication.shared
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"; preferences.shellIntegration = false
        return try TerminalView(headless: false, forceSoftware: true, forceShaderFailure: false, initial: preferences)
    }
    // Use a real nonblocking notification pipe independently of shell timing.
    private func waitForDeferredWake(_ terminal: TerminalView) async throws {
        let end = Date().addingTimeInterval(2)
        while !terminal.coreWakePaused, Date() < end {
            terminal.requestAutomaticRefresh()
            let lease = try terminal.session.acquireControl(actor: "fixture")
            try terminal.session.releaseControl(lease)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(terminal.coreWakePaused)
    }
    func testClosingTheSessionWhilePausedRetiresTheNotificationSource() async throws {
        let terminal = try livePane()
        defer { terminal.shutdown() }
        try await waitForDeferredWake(terminal)
        try terminal.session.closeForNotificationTest()
        let end = Date().addingTimeInterval(2)
        while terminal.hasCoreWakeSource, Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertFalse(terminal.hasCoreWakeSource)
        XCTAssertFalse(terminal.coreWakePaused)
    }
    func testReleasingAPausedPaneWithoutExplicitShutdownBalancesTheSource() async throws {
        weak var released: TerminalView?
        do {
            let terminal = try livePane()
            released = terminal
            try await waitForDeferredWake(terminal)
        }
        let end = Date().addingTimeInterval(2)
        while released != nil, Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNil(released)
    }
    func testLiveWakeBurstDeliversFinalLeaseAndRearmsOnVisibilityAndInput() async throws {
        let terminal = try livePane()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        terminal.isHidden = true
        defer { terminal.shutdown(); window.close() }
        XCTAssertTrue(terminal.hasCoreWakeSource)

        try await waitForDeferredWake(terminal)
        for _ in 0..<160 {
            let lease = try terminal.session.acquireControl(actor: "burst")
            try terminal.session.releaseControl(lease)
        }
        let last = try terminal.session.acquireControl(actor: "final-owner")
        XCTAssertTrue(terminal.coreWakePaused)
        let end = Date().addingTimeInterval(2)
        while terminal.snapshot?.control?.owner != "final-owner", Date() < end {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(terminal.snapshot?.control?.owner, "final-owner")
        try terminal.session.releaseControl(last)
        try await waitForDeferredWake(terminal)
        terminal.isHidden = false
        XCTAssertFalse(terminal.coreWakePaused)
        try await waitForDeferredWake(terminal)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        XCTAssertFalse(terminal.coreWakePaused, "changing focus must not wait on a background deadline")
        terminal.isHidden = true
        try await waitForDeferredWake(terminal)
        terminal.send("\r")
        XCTAssertFalse(terminal.coreWakePaused)
        try await waitForDeferredWake(terminal)
        terminal.shutdown()
        XCTAssertFalse(terminal.hasCoreWakeSource)
        XCTAssertFalse(terminal.coreWakePaused)
    }
    func testFramesWithNothingToDrawStartNoRaster() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: TerminalPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        var rasters = 0, handoffs: [UInt64] = []
        terminal.onNativeFrameEvent = {
            if case .rasterStarted = $0 { rasters += 1 }
            if case .handedOff(let revision) = $0 { handoffs.append(revision) }
        }
        func settle(_ done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(2)
            while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertTrue(done())
            // Let a raster in flight hand its frame off, so the next snapshot meets an idle renderer.
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        _ = try terminal.session.call("feed", ["text": "TEXT"])
        terminal.poll()
        try await settle { terminal.snapshot?.text.contains("TEXT") == true && rasters > 0 }

        // A title is not drawn in the grid: the frame on screen is already current.
        var drawn = rasters
        _ = try terminal.session.call("feed", ["text": "\u{1b}]0;renamed\u{07}"])
        terminal.poll()
        try await settle { terminal.snapshot?.title == "renamed" }
        XCTAssertEqual(rasters, drawn, "a title change repainted an unchanged grid")
        XCTAssertEqual(handoffs.last, terminal.snapshot?.revision, "observers still learn the revision is on screen")

        // A committed character reaches the screen as the program's echo, not as a frame of its own.
        terminal.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(rasters, drawn, "typing drew a frame before any output changed")
        // Replacing a composition does change the screen.
        terminal.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle { rasters > drawn }
        drawn = rasters
        terminal.insertText("か", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle { rasters > drawn }

        // Text still draws.
        drawn = rasters
        _ = try terminal.session.call("feed", ["text": "MORE"])
        terminal.poll()
        try await settle { terminal.snapshot?.text.contains("MORE") == true && rasters > drawn }
    }
    func testHiddenPaneAppliesSnapshotsWithoutRasterAndRestoresRendering() async throws {
        _ = NSApplication.shared
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: TerminalPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 240), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false; window.contentView = terminal
        defer { terminal.shutdown(); window.close() }
        var rasters = 0
        terminal.onNativeFrameEvent = { if case .rasterStarted = $0 { rasters += 1 } }
        _ = try terminal.session.call("feed", ["text": "BEFORE_HIDE"])
        terminal.poll()
        var deadline = Date().addingTimeInterval(2)
        while (terminal.snapshot?.text.contains("BEFORE_HIDE") != true || rasters == 0), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(terminal.snapshot?.text.contains("BEFORE_HIDE") == true); XCTAssertGreaterThan(rasters, 0)

        terminal.isHidden = true
        XCTAssertTrue(terminal.isHidden, "the integration setup must really hide the pane")
        let hiddenRasterCount = rasters
        _ = try terminal.session.call("feed", ["text": "\r\nHIDDEN_UPDATE"])
        terminal.poll()
        deadline = Date().addingTimeInterval(2)
        while terminal.snapshot?.text.contains("HIDDEN_UPDATE") != true, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(terminal.snapshot?.text.contains("HIDDEN_UPDATE") == true)
        XCTAssertEqual(rasters, hiddenRasterCount, "a hidden pane must not rasterize hidden frames")
        XCTAssertNil(terminal.gridDamage.rows, "the next visible frame needs full damage")

        terminal.isHidden = false
        _ = try terminal.session.call("feed", ["text": "\r\nVISIBLE_AGAIN"])
        terminal.poll()
        deadline = Date().addingTimeInterval(2)
        while (terminal.snapshot?.text.contains("VISIBLE_AGAIN") != true || rasters == hiddenRasterCount), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(terminal.snapshot?.text.contains("VISIBLE_AGAIN") == true)
        XCTAssertGreaterThan(rasters, hiddenRasterCount, "restoration must render the latest snapshot")
    }

    func testNativePolicyKeepsHiddenCadenceAndBypassesForFocusOrInteraction() {
        XCTAssertEqual(TerminalView.refreshInterval(visible: false, focused: true, recentInput: true), 0.25)
        XCTAssertEqual(TerminalView.refreshInterval(visible: true, focused: true, recentInput: false), 0)
        XCTAssertEqual(TerminalView.refreshInterval(visible: true, focused: false, recentInput: true), 0)
        XCTAssertEqual(TerminalView.refreshInterval(visible: true, focused: false, recentInput: false), 1.0 / 30)
    }

    func testOnlyHiddenDirectTerminalWatchersCoalesceBurstsAtTwoHertz() {
        for visible in [false, true] {
            for focused in [false, true] {
                for recent in [false, true] {
                    let standard = TerminalView.refreshInterval(visible: visible, focused: focused, recentInput: recent)
                    let direct = TerminalView.refreshInterval(visible: visible, focused: focused, recentInput: recent,
                                                              directTerminalUpdates: true)
                    XCTAssertEqual(direct, !visible && !recent ? 0.5 : standard)
                    if !visible { XCTAssertEqual(standard, 0.25) }
                }
            }
        }
    }
}
