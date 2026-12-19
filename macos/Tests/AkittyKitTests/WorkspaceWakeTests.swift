import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    /// Let pending prompt output and deferred refreshes drain before requiring
    /// synchronous wake handling. A subscribed idle pane has a 15-second timer.
    @MainActor static func waitForIdleWakePanes(_ panes: [TerminalView]) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            let counts = panes.map(\.workspaceCounters)
            try await Task.sleep(for: .milliseconds(650))
            if panes.allSatisfy(\.hasWorkspaceUpdateSource), panes.map(\.workspaceCounters) == counts { return }
        }
        throw AkittyError.core("Wake check panes never became idle with updates enabled.")
    }

    @MainActor func testWakeRefreshesBothWorkspaceGroupsAndReleasesAClosedOne() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        func open(_ name: String) async throws -> TerminalWindow {
            let group = try await client.open(.init(host: nil, name: name), create: true, directory: nil,
                instance: nil, allowRequests: false, preferences: .init(), starter: .three)
            let window = try app.showWorkspaceTerminal(group)
            try await waitForLayout(window, count: 3)
            window.window?.orderOut(nil)
            return window
        }
        func wake(_ views: [TerminalView], fromWorker: Bool = false) async throws {
            try await Self.waitForIdleWakePanes(views)
            let before = views.map(\.workspaceCounters)
            var starts = Array(repeating: 0, count: views.count)
            for (index, view) in views.enumerated() {
                view.onNativeFrameEvent = { if case .snapshotStarted = $0 { starts[index] += 1 } }
            }
            defer { views.forEach { $0.onNativeFrameEvent = nil } }
            let center = NSWorkspace.shared.notificationCenter
            let name = NSWorkspace.didWakeNotification
            if fromWorker {
                await Task.detached { center.post(name: name, object: nil) }.value
            } else {
                center.post(name: name, object: nil)
            }
            XCTAssertEqual(starts, Array(repeating: 1, count: views.count))
            for _ in 0..<200 {
                if zip(views, before).allSatisfy({ $0.workspaceCounters.snapshotReplies > $1.snapshotReplies }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            for (view, count) in zip(views, before) {
                XCTAssertGreaterThan(view.workspaceCounters.snapshotReplies, count.snapshotReplies)
                XCTAssertEqual(view.workspaceCounters.timerTicks, count.timerTicks)
                XCTAssertEqual(view.workspaceCounters.fallbackTransitions, count.fallbackTransitions)
                XCTAssertEqual(view.workspaceCounters.snapshotFailures, count.snapshotFailures)
                XCTAssertEqual(view.workspaceDisplayState, .notifications)
            }
            XCTAssertEqual(starts, Array(repeating: 1, count: views.count))
        }

        let live = try await open("awake")
        let liveViews = live.panes.map(\.terminal)
        XCTAssertEqual(liveViews.count, 3)
        XCTAssertEqual(live.tabs.numberOfTabViewItems, 2)
        weak var releasedView: TerminalView?
        do {
            let closing = try await open("closing")
            let closingViews = closing.panes.map(\.terminal)
            XCTAssertEqual(closingViews.count, 3)
            releasedView = closingViews.first
            try await wake(liveViews + closingViews)
            closing.window?.close()
            XCTAssertEqual(app.windows.count, 1)
            XCTAssertTrue(app.windows.first === live)
            XCTAssertTrue(closingViews.allSatisfy { $0.session.workspaceDisconnected })
            let stopped = closingViews.map(\.workspaceCounters)
            try await wake(liveViews, fromWorker: true)
            XCTAssertEqual(closingViews.map(\.workspaceCounters), stopped)
        }
        for _ in 0..<200 where releasedView != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(releasedView)
        live.window?.close()
        XCTAssertTrue(app.windows.isEmpty)
        let next = try await open("later")
        let attached = next.panes.map(\.terminal)
        try await wake(attached)
        let attachment = try XCTUnwrap(attached.first?.session.workspacePane?.attachment)
        attachment.disconnect()
        // The async writer-ended notification has not reached these views yet.
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(attached.allSatisfy { $0.workspaceDisconnectReported && !$0.hasWorkspaceUpdateSource })
    }
}
