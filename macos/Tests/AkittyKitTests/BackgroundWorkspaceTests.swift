import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    @MainActor func detachedEntry(_ client: WorkspaceClient, target: WorkspaceTarget) async throws -> WorkspaceListing {
        for _ in 0..<40 {
            let entries = try await client.list(host: target.host)
            if let entry = entries.first(where: { $0.name == target.name && RemoteWorkspaceLease.eligible($0) }) {
                return entry
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AkittyError.core("Workspace did not detach.")
    }

    @MainActor private func backgroundFixture() async throws -> (WorkspaceClient, WorkspaceTarget, WorkspaceListing) {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let target = WorkspaceTarget(host: nil, name: "background")
        let opening = try await client.open(target, create: true, directory: nil, instance: nil,
                                            allowRequests: false, preferences: .init(), starter: .three)
        opening.discard()
        return (client, target, try await detachedEntry(client, target: target))
    }

    @MainActor func testBackgroundWorkspaceKeepsPIDAndTransfersCompleteLayoutOnlyAfterRevocation() async throws {
        let (client, target, entry) = try await backgroundFixture()
        let app = AkittyApplication(workspaceClient: client)
        let ordinary = try TerminalView(headless: true, forceSoftware: true)
        let phone = RemoteControlController(candidates: { [ordinary] }, makeTunnel: { WorkspacePhoneTunnel() },
                                            assets: { _ in Data("page".utf8) })
        defer { phone.stop(); ordinary.shutdown(); app.windows.forEach { $0.window?.close() } }
        let initial = try await client.open(target, create: false, directory: nil, instance: nil,
                                            workspaceID: entry.workspace_id, allowRequests: false, preferences: .init())
        let original = try app.mountWorkspace(initial)
        try await waitForLayout(original, count: 3)
        let first = try XCTUnwrap(original.active)
        first.send("printf '\\np=%d!\\n' \"$$\"\r")
        let before = try await waitForScreen(first) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(before))
        original.window?.close()
        let current = try await detachedEntry(client, target: target)
        let lease = try await RemoteWorkspaceLease.acquire(current, host: nil, client: client) { layout in
            XCTAssertEqual(layout.ids, [1, 2, 3])
            return [1, 3]
        }
        let view = try XCTUnwrap(lease.panes.first)
        XCTAssertEqual(lease.panes.compactMap { $0.session.workspacePane?.id }, [1, 3])
        XCTAssertEqual(view.snapshot?.cols, before.cols)
        XCTAssertEqual(view.snapshot?.rows, before.rows)
        XCTAssertEqual(view.snapshot.flatMap(Self.pid), pid)
        XCTAssertTrue(lease.panes.allSatisfy { $0.window == nil && !$0.session.acceptsLocalAgentRequests })
        XCTAssertTrue(app.windows.isEmpty)
        try phone.startBackground(lease) { opening in
            XCTAssertFalse(phone.isActive)
            XCTAssertTrue(view.isShutdown)
            XCTAssertNil(view.onRemoteSnapshot)
            XCTAssertTrue(opening.sessions.first === view.session)
            XCTAssertEqual(opening.layout?.ids, [1, 2, 3])
            try app.showWorkspaceTerminal(opening)
        }
        let share = try XCTUnwrap(phone.activeShares.first)
        XCTAssertEqual(share.backgroundTarget, target)
        XCTAssertEqual(share.session?.paneIDs.count, 2)
        XCTAssertFalse(phone.canAdd(ordinary))
        XCTAssertFalse(phone.canStartAnother(view))
        XCTAssertThrowsError(try phone.startBackground(lease) { _ in XCTFail() })
        XCTAssertTrue(phone.isSharing(view))
        let busy = try await client.list(host: nil)
        XCTAssertTrue(busy.contains { $0.attached && !RemoteWorkspaceLease.eligible($0) })
        do {
            let other = try await client.open(target, create: false, directory: nil, instance: nil,
                                              workspaceID: entry.workspace_id, allowRequests: false, preferences: .init())
            other.discard()
            XCTFail("A second writer acquired the workspace")
        } catch {}
        XCTAssertEqual(view.sendFromPhone("printf '\\nBACK_%d\\n' \"$$\"\r", paste: false), .sent)
        for _ in 0..<100 where view.snapshot?.text.contains("BACK_\(pid)") != true {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(view.snapshot?.text.contains("BACK_\(pid)") == true)
        try share.openOnMac()
        XCTAssertEqual(view.sendFromPhone("exit\r", paste: false), .unavailable)
        let restored = try XCTUnwrap(app.windows.first)
        try await waitForLayout(restored, count: 3)
        let pane = try XCTUnwrap(restored.active)
        _ = try await waitForScreen(pane) { $0.text.contains("BACK_\(pid)") }
        XCTAssertTrue(pane.session === view.session)
    }

    @MainActor func testBackgroundWorkspaceRefusesStaleIDAndReleasesFailedSetupAndTakeover() async throws {
        let (client, target, entry) = try await backgroundFixture()
        for selection: Set<UInt32>? in [nil, [], [2, 99]] {
            do {
                let lease = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in
                    guard let selection else { throw CancellationError() }
                    return selection
                }
                lease.release()
                XCTFail("Invalid selection accepted")
            } catch {}
            _ = try await detachedEntry(client, target: target)
        }
        let failed = RemoteControlController(assets: { _ in nil })
        defer { failed.stop() }
        let bad = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in [1] }
        try failed.startBackground(bad) { _ in XCTFail() }
        _ = try await detachedEntry(client, target: target)
        XCTAssertFalse(bad.ready)
        let phone = RemoteControlController(makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop() }
        let lease = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in [2] }
        try phone.startBackground(lease) { _ in throw AkittyError.core("Mount failed") }
        let share = try XCTUnwrap(phone.activeShares.first)
        XCTAssertThrowsError(try share.openOnMac())
        XCTAssertFalse(phone.isActive)
        _ = try await detachedEntry(client, target: target)
        let previous = try await client.open(target, create: false, directory: nil, instance: nil,
                                             workspaceID: entry.workspace_id, allowRequests: false, preferences: .init())
        _ = try await Task.detached { try previous.sessions[0].endWorkspace() }.value
        previous.discard()
        let replacement = try await client.open(target, create: true, directory: nil, instance: nil,
                                                allowRequests: false, preferences: .init(), starter: .three)
        replacement.discard()
        let fresh = try await detachedEntry(client, target: target)
        XCTAssertNotEqual(entry.workspace_id, fresh.workspace_id)
        do {
            let wrong = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in XCTFail(); return [1] }
            wrong.release()
            XCTFail("Reused a name after deletion")
        } catch {}
    }

    @MainActor func testBackgroundWorkspaceReleasesWriterOnEveryEndPath() async throws {
        let (client, target, entry) = try await backgroundFixture()
        let phone = RemoteControlController(makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop() }
        for cause in ["stop", "deny", "expire", "network", "sleep", "lock", "quit", "disconnect", "exit"] {
            let lease = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in [1, 3] }
            try phone.startBackground(lease) { _ in XCTFail() }
            let session = try XCTUnwrap(phone.activeShares.first?.session)
            switch cause {
            case "stop": phone.stopActive()
            case "deny": session.end(.denied)
            case "expire": session.end(.expired)
            case "network": session.end(.closed)
            case "sleep": NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            case "lock": NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            case "quit": phone.stop(terminating: true)
            case "disconnect": lease.panes.first?.session.workspacePane?.attachment.disconnect()
            default: XCTAssertEqual(lease.panes.last?.sendFromPhone("exit\r", paste: false), .sent)
            }
            _ = try await detachedEntry(client, target: target)
            XCTAssertFalse(phone.isActive, cause)
            XCTAssertTrue(lease.panes.allSatisfy { $0.isShutdown && $0.onRemoteSnapshot == nil }, cause)
            phone.stop()
        }
    }
}

extension WorkspaceTests {
    @MainActor func testBackgroundWorkspaceCancelsPendingReviewOnSleepAndTimeout() async throws {
        let (client, target, _) = try await backgroundFixture()
        let app = AkittyApplication(workspaceClient: client)
        let phone = RemoteControlController(makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        app.remoteControl = phone
        defer { phone.stop() }
        for cancel in [false, true] {
            var dialogs: [String] = []
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    guard let window = NSApp.modalWindow, let name = window.identifier?.rawValue,
                          dialogs.last != name else { return }
                    dialogs.append(name)
                    switch name {
                    case "background-host", "background-picker":
                        NSApp.stopModal(withCode: .alertFirstButtonReturn)
                    case "background-review":
                        func boxes(_ view: NSView) -> [NSButton] {
                            if let button = view as? NSButton, button.accessibilityIdentifier().hasPrefix("background-pane-") {
                                return [button]
                            }
                            return view.subviews.flatMap { boxes($0) }
                        }
                        let choices = boxes(window.contentView!)
                        XCTAssertEqual(choices.count, 3)
                        XCTAssertTrue(choices.allSatisfy { $0.state == .off })
                        if cancel {
                            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
                        } else {
                            choices.last?.state = .on
                            NSApp.stopModal(withCode: .alertFirstButtonReturn)
                        }
                    default:
                        XCTFail("Unexpected dialog")
                        NSApp.abortModal()
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            defer { timer.invalidate() }
            app.shareDetachedWorkspace(nil)
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(25))
                if !app.choosingWorkspace && !dialogs.isEmpty { break }
            }
            XCTAssertEqual(dialogs, ["background-host", "background-picker", "background-review"])
            XCTAssertEqual(phone.sharedPaneCount, cancel ? 0 : 1)
            XCTAssertTrue(app.windows.isEmpty)
            phone.stop()
            _ = try await detachedEntry(client, target: target)
        }
        let finished = expectation(description: "Pending selection times out")
        phone.chooseBackground(timeoutInterval: 0.05) {
            defer { finished.fulfill() }
            try? await Task.sleep(for: .seconds(3))
            XCTAssertTrue(Task.isCancelled)
        }
        await fulfillment(of: [finished], timeout: 2)
    }
}

extension WorkspaceTests {
    @MainActor func testBackgroundWorkspaceRepeatedStopReleasesViewsAndWriters() async throws {
        let daemon = Process()
        let (helper, env) = try await privateWorkspaceHelper(daemon: daemon)
        let client = WorkspaceClient(helper: helper, environment: env)
        let target = WorkspaceTarget(host: nil, name: "cycles")
        let group = try await client.open(target, create: true, directory: nil, instance: nil,
                                          allowRequests: false, preferences: .init(), starter: .three)
        group.discard()
        let phone = RemoteControlController(makeTunnel: { WorkspacePhoneTunnel() }, assets: { _ in Data("page".utf8) })
        defer { phone.stop() }

        func report(_ pid: pid_t, cycle: Int) throws {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            let stride = MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
            let bytes = fds.withUnsafeMutableBytes {
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            var children = [pid_t](repeating: 0, count: 256)
            let count = children.withUnsafeMutableBytes {
                proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
            }
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size, bytes > 0,
                  Int(bytes) < fds.count * stride, count >= 0 else {
                throw AkittyError.core("Background workspace resource counts unavailable")
            }
            let role = pid == getpid() ? "app" : "daemon"
            print("Background workspace \(cycle) \(role) descriptors=\(Int(bytes) / stride) threads=\(info.pti_threadnum) children=\(count)")
        }

        for cycle in 1...12 {
            weak var borrowed: TerminalView?
            do {
                let entry = try await detachedEntry(client, target: target)
                let lease = try await RemoteWorkspaceLease.acquire(entry, host: nil, client: client) { _ in [1, 3] }
                borrowed = lease.panes.first
                try phone.startBackground(lease) { _ in XCTFail() }
                XCTAssertEqual(phone.sharedPaneCount, 2)
                phone.stop()
            }
            _ = try await detachedEntry(client, target: target)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(borrowed)
            XCTAssertTrue(phone.shares.isEmpty)
            if cycle == 1 || cycle.isMultiple(of: 4) {
                try report(getpid(), cycle: cycle)
                try report(daemon.processIdentifier, cycle: cycle)
            }
        }
    }
}
