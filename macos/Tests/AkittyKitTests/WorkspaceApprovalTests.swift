@testable import AgentIPC
import AppKit
import AppIntents
import XCTest
@testable import AkittyKit

@MainActor final class WorkspaceApprovalTests: XCTestCase {
    @MainActor private final class Fixture {
        let root = URL(fileURLWithPath: "/tmp/ak-ap-" + UUID().uuidString)
        let app: AkittyApplication
        private(set) var daemon = Process()
        let suite = "AkittyWorkspaceTests.\(UUID())"
        let helper: URL
        let environment: [String: String]
        let defaults: UserDefaults
        private(set) var service: AgentRequests
        let target = WorkspaceTarget(host: nil, name: "build-local")
        var socket: String { root.appendingPathComponent("requests.sock").path }

        init(previous: URL? = nil, constrained: Bool = false) throws {
            _ = NSApplication.shared
            let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let binaries = ProcessInfo.processInfo.environment["AKITTY_RUST_LIB_DIR"].map { URL(fileURLWithPath: $0) }
                ?? repository.appendingPathComponent("target/debug")
            let contents = root.appendingPathComponent("Fixture.app/Contents")
            helper = contents.appendingPathComponent("MacOS/akitty-workspace")
            let resources = contents.appendingPathComponent("Resources")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            let source = previous?.appendingPathComponent("target/debug") ?? binaries
            try FileManager.default.copyItem(at: source.appendingPathComponent("akitty-workspace"), to: helper)
            try FileManager.default.copyItem(at: (previous ?? repository).appendingPathComponent("macos/Sources/AkittyKit/Resources/shell-integration"),
                                              to: resources.appendingPathComponent("shell-integration"))
            var variables = ProcessInfo.processInfo.environment
            variables["AKITTY_WORKSPACE_DIR"] = root.appendingPathComponent("daemon").path
            variables["AKITTY_WORKSPACE_TEST_PARENT"] = "1"
            variables["HOME"] = root.path
            variables["ZDOTDIR"] = root.path
            environment = variables
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let app = AkittyApplication(workspaceClient: WorkspaceClient(helper: helper, environment: variables))
            self.app = app
            service = AgentRequests(source: { app.windows.flatMap(\.panes).map(\.terminal) },
                                    store: AgentEventStore(directory: root.appendingPathComponent("events")),
                                    path: root.appendingPathComponent("requests.sock").path, approvalDefaults: defaults)
            service.cooldownInterval = 0
            try startDaemon(constrained: constrained)
            try service.setEnabled(true)
        }

        func restartService() throws {
            // Keep the daemon and event writer. Rebuild the service and
            // reload the archive without sharing any request objects.
            service.stop()
            let app = app
            service = AgentRequests(source: { app.windows.flatMap(\.panes).map(\.terminal) },
                                    store: service.store, path: socket, approvalDefaults: defaults)
            service.cooldownInterval = 0
            try service.setEnabled(true)
            service.archive.flush()
        }

        func startDaemon(constrained: Bool = false) throws {
            guard !daemon.isRunning else { throw AkittyError.core("The test daemon is still running.") }
            daemon = Process()
            if constrained {
                // Set both limits on the child only. The daemon normally raises the soft limit on macOS.
                daemon.executableURL = URL(fileURLWithPath: "/bin/sh")
                daemon.arguments = ["-c", #"ulimit -n 96 || exit 1; exec "$1" serve"#, "workspace-test", helper.path]
            } else {
                daemon.executableURL = helper
                daemon.arguments = ["serve"]
            }
            daemon.environment = environment
            do { try daemon.run() }
            catch { throw AkittyError.core("Starting the test workspace daemon failed. \(error)") }
        }

        func shutdown() {
            service.stop()
            for controller in app.windows { controller.window?.close() }
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func replaceHelper() throws {
            // An in-place update moves the whole bundle before removing it.
            // The fixture's replacement has the same ad hoc signing identity.
            let app = root.appendingPathComponent("Fixture.app")
            let prior = root.appendingPathComponent("Previous.app")
            try FileManager.default.moveItem(at: app, to: prior)
            try FileManager.default.copyItem(at: prior, to: app)
            try FileManager.default.removeItem(at: prior)
        }

        // Cancel a stalled list at the readiness deadline. Only the read-only
        // catalog may be retried, never the create or attach that follows.
        private func waitForWorkspace(instance: String?, within: Duration) async throws {
            let client = app.workspaceClient, name = target.name
            let deadline = ContinuousClock.now + within
            let timeout = AkittyError.core("Workspace readiness timed out for \(name).")
            try await withThrowingTaskGroup(of: Void.self) { group in
                defer { group.cancelAll() }
                group.addTask {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    throw timeout
                }
                group.addTask {
                    while ContinuousClock.now < deadline {
                        try Task.checkCancellation()
                        let catalog: WorkspaceCatalog
                        do { catalog = try await client.catalog(host: nil, existingLocalOnly: true) }
                        catch {
                            // A replacement helper can inherit a stale socket path
                            // until it finishes starting. Keep the last error visible.
                            try Task.checkCancellation()
                            if ContinuousClock.now + .milliseconds(20) >= deadline { throw error }
                            try await Task.sleep(for: .milliseconds(20))
                            continue
                        }
                        let entry = catalog.entries.first { $0.name == name }
                        let ready = instance.map { entry?.approval_instance == $0 && entry?.attached == false } ?? (entry == nil)
                        if ready && ContinuousClock.now < deadline { return }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    throw timeout
                }
                try await group.next()
            }
        }

        func open(instance: String? = nil, allowRequests: Bool = true, shell: String = "/bin/bash",
                  layouts: Bool = false, readiness: Duration = .seconds(5)) async throws -> TerminalView {
            let target = target, environment = environment, helper = helper, root = root
            try await waitForWorkspace(instance: instance, within: readiness)
            try Task.checkCancellation()
            let session = try await LocalSocket.blocking {
                var prefs = TerminalPreferences()
                prefs.shell = shell
                prefs.folderHistory = false
                return try WorkspaceApproval.open(target, instance: instance, allowRequests: allowRequests,
                                                  preferences: prefs, directory: root.path, helper: helper,
                                                  environment: environment, layouts: layouts)
            }
            try app.showWorkspaceTerminal(session)
            let pane = try XCTUnwrap(app.windows.last?.active)
            try await wait { pane.poll(); return pane.snapshot?.shell?.ready == true }
            return pane
        }

        func startReviewedProject() async throws -> TerminalWindow {
            var prefs = TerminalPreferences()
            prefs.shell = "/bin/bash"; prefs.shellIntegration = true
            try await wait { FileManager.default.fileExists(atPath: self.root.appendingPathComponent("daemon/session.sock").path) }
            let opening = try await app.workspaceClient.open(target, create: true, directory: root.path, instance: nil,
                allowRequests: true, preferences: prefs, starter: .five)
            let owner = try app.showWorkspaceTerminal(opening)
            try await wait {
                owner.panes.forEach { $0.terminal.poll() }
                return owner.panes.count == 5 && owner.panes.allSatisfy { $0.terminal.snapshot?.shell?.ready == true }
            }
            return owner
        }

        func reopenProjectWithoutReview() async throws -> TerminalWindow {
            let client = app.workspaceClient
            var row: WorkspaceListing?
            for _ in 0..<200 {
                row = try await client.list(host: nil).first
                if row?.attached == false { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let saved = try XCTUnwrap(row)
            XCTAssertFalse(saved.attached)
            XCTAssertEqual(saved.pane_count, 5)
            let fresh = try await client.open(target, create: false, directory: nil, instance: saved.approval_instance,
                workspaceID: saved.workspace_id, allowRequests: false, preferences: .init())
            XCTAssertTrue(fresh.sessions.allSatisfy { !$0.acceptsLocalAgentRequests && !$0.workspaceDisconnected })
            return try app.showWorkspaceTerminal(fresh)
        }

        func wait(line: Int = #line, _ condition: () throws -> Bool) async throws {
            for _ in 0..<300 {
                if try condition() { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw AkittyError.core("Timed out waiting for workspace state at line \(line). \(service.failure ?? "")")
        }

        func send(_ fields: [String: Any], timeout: TimeInterval = 12) async throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: ["version": 1].merging(fields) { _, value in value })
            let path = socket
            // Multiple synchronous test clients can wait for the same human
            // decision. Never occupy the cooperative executor while waiting.
            let reply = try await LocalSocket.blocking {
                try LocalSocket.request(data, path: path, timeout: timeout)
            }
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }

        func list() async throws -> [[String: Any]] {
            let reply = try await send(["op": "list"])
            return try XCTUnwrap((reply["data"] as? [String: Any])?["panes"] as? [[String: Any]])
        }

        func answer(_ pane: TerminalView, allow: Bool) async throws {
            let window = try XCTUnwrap(pane.window)
            try await wait { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            window.endSheet(sheet, returnCode: allow ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        }
    }

    /// Drive the real host and workspace dialogs in the test application only.
    @MainActor final class Picker {
        enum Mode { case shortcut, menu(prefill: String), reattach(localReview: Bool?), overview(show: Bool, review: Bool = false) }
        let decisions: [Bool?]
        let target: WorkspaceTarget
        private let mode: Mode
        var cancelTask: (() -> Void)?
        var choose: ((NSPopUpButton, NSButton, NSWindow) -> Void)?
        private(set) var dialogs: [String] = []
        private var timer: Timer?
        private weak var answered: NSWindow?
        private weak var parent: NSWindow?

        init(_ decisions: [Bool?], target: WorkspaceTarget = .init(host: nil, name: "build-local"),
             mode: Mode = .shortcut, in parent: NSWindow? = nil) {
            self.decisions = decisions
            self.target = target
            self.mode = mode
            self.parent = parent
            let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.answer() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: parent == nil ? .modalPanel : .common)
        }
        func stop() { timer?.invalidate() }

        private func answer() {
            guard let window = parent?.attachedSheet ?? NSApp.modalWindow, window !== answered, let name = window.identifier?.rawValue,
                  ["workspace-host-dialog", "workspace-reconnect-dialog", "workspace-picker-dialog"].contains(name) else { return }
            answered = window
            if let parent {
                XCTAssertTrue(window.sheetParent === parent)
                XCTAssertNil(NSApp.modalWindow)
            }
            func finish(_ result: NSApplication.ModalResponse) {
                if let parent = window.sheetParent { parent.endSheet(window, returnCode: result) }
                else { NSApp.stopModal(withCode: result) }
            }
            func find(_ id: String, in view: NSView) -> NSView? {
                if view.accessibilityIdentifier() == id { return view }
                for child in view.subviews {
                    if let result = find(id, in: child) { return result }
                }
                return nil
            }
            let index = dialogs.count
            dialogs.append(name)
            guard decisions.indices.contains(index), let content = window.contentView else {
                XCTFail("Unexpected workspace dialog")
                finish(.abort)
                return
            }
            if name == "workspace-reconnect-dialog" {
                switch mode {
                case .shortcut, .menu, .overview: XCTFail("Unexpected original workspace prompt")
                case .reattach: break
                }
                func labels(_ view: NSView) -> [String] {
                    ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
                }
                let display = labels(content).joined(separator: "\n")
                XCTAssertTrue(display.contains(target.name))
                XCTAssertTrue(display.contains(target.host ?? "this Mac"))
                XCTAssertNil(find("workspace-host", in: content))
                XCTAssertEqual(window.defaultButtonCell?.title, "Check Workspace")
            } else if name == "workspace-host-dialog" {
                if case .reattach = mode { XCTFail("The original host must be fixed") }
                if case .overview = mode { XCTFail("The overview action must never ask for a host") }
                guard let host = find("workspace-host", in: content) as? NSTextField else {
                    XCTFail("Missing workspace host field")
                    finish(.abort)
                    return
                }
                if case .menu(let prefill) = mode { XCTAssertEqual(host.stringValue, prefill) }
                else { XCTAssertTrue(host.stringValue.isEmpty, "A shortcut must start with an empty host") }
                host.stringValue = target.host ?? ""
            } else {
                let picker = find("workspace-picker", in: content) as? NSPopUpButton
                let box = find("workspace-local-approval", in: content) as? NSButton
                if let choose, let picker, let box { choose(picker, box, window) }
                else { XCTAssertEqual(picker?.numberOfItems, 1) }
                XCTAssertTrue(picker?.titleOfSelectedItem?.contains(target.name) == true)
                switch mode {
                case .shortcut: XCTAssertNil(box)
                case .menu: XCTAssertEqual(box?.state, .off)
                case .overview(let show, let review):
                    XCTAssertEqual(window.defaultButtonCell?.title, show ? "Show Window" : "Attach")
                    if show {
                        XCTAssertNil(box)
                        XCTAssertTrue(picker?.titleOfSelectedItem?.contains("Open in this app") == true)
                        XCTAssertFalse(picker?.titleOfSelectedItem?.contains("local approvals") == true)
                    } else {
                        XCTAssertEqual(box?.state, .off)
                        if review { box?.state = .on }
                    }
                case .reattach(let review):
                    XCTAssertEqual(window.defaultButtonCell?.title, "Reattach")
                    if let review {
                        XCTAssertEqual(box?.state, .off)
                        if review { box?.state = .on }
                    } else { XCTAssertNil(box) }
                }
            }
            if let confirm = decisions[index] {
                finish(confirm ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            } else {
                cancelTask?()
            }
        }
    }

    func testOverviewFindsTheOriginalFivePanesAfterRelaunchWithoutRestoringReview() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let owner = try await fixture.startReviewedProject()
        let old = try XCTUnwrap(owner.active)
        let id = try XCTUnwrap(old.session.workspacePane?.attachment.workspaceID)
        let order = owner.panes.map { $0.terminal.session.workspacePane?.id }
        let window = try XCTUnwrap(owner.window)
        let area = window.screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size }
        let normal = NSSize(width: min(860, floor(area?.width ?? 860)), height: min(540, floor(area?.height ?? 540)))
        window.setContentSize(normal)
        window.layoutIfNeeded()
        old.send("echo $$ > overview-before\r")
        let before = fixture.root.appendingPathComponent("overview-before")
        try await fixture.wait { (try? Data(contentsOf: before).isEmpty) == false }
        owner.window?.close()
        try await fixture.wait { fixture.app.windows.isEmpty && old.isShutdown }

        let client = fixture.app.workspaceClient
        let app = AkittyApplication(workspaceClient: client)
        app.workspaceDefaults = fixture.defaults
        app.workspaceDefaults.set("prior-ssh", forKey: "lastWorkspaceHost")
        defer { app.agentOverview?.close(); app.windows.forEach { $0.window?.close() } }
        app.showAgentOverview(nil)
        let overview = try XCTUnwrap(app.agentOverview), parent = try XCTUnwrap(overview.window)
        let button = overview.localWorkspacesButton
        overview.search.stringValue = "nothing matches"
        overview.refresh()
        XCTAssertTrue(overview.entries.isEmpty)
        XCTAssertFalse(app.choosingWorkspace)
        XCTAssertEqual(button.title, "Local Workspaces…")
        for confirm in [false, true] {
            let picker = Picker([confirm], mode: .overview(show: false), in: parent)
            defer { picker.stop() }
            button.performClick(nil)
            try await fixture.wait { picker.dialogs.count == 1 && !app.choosingWorkspace && button.title != "Cancel" }
            XCTAssertEqual(picker.dialogs, ["workspace-picker-dialog"])
            XCTAssertEqual(app.workspaceDefaults.string(forKey: "lastWorkspaceHost"), "prior-ssh")
            XCTAssertEqual(app.windows.count, confirm ? 1 : 0)
            XCTAssertEqual(overview.search.stringValue, "nothing matches")
        }
        let current = try XCTUnwrap(app.windows.first)
        let active = try XCTUnwrap(current.active)
        XCTAssertEqual(active.session.workspacePane?.attachment.workspaceID, id)
        XCTAssertEqual(current.panes.map { $0.terminal.session.workspacePane?.id }, order)
        XCTAssertEqual(current.window?.contentView?.bounds.size, normal)
        XCTAssertEqual(current.panes.count, 5)
        XCTAssertTrue(current.panes.allSatisfy { !$0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertTrue(overview.openPaneCount.stringValue.contains("0 of 5 open panes"))
        // A fresh attachment must see its first screen before it accepts input.
        try await fixture.wait { active.snapshot?.shell?.ready == true }
        active.send("echo $$ > overview-after\r")
        let after = fixture.root.appendingPathComponent("overview-after")
        try await fixture.wait { (try? Data(contentsOf: after).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: before), try Data(contentsOf: after))
        let picker = Picker([true], mode: .overview(show: true), in: parent)
        defer { picker.stop() }
        button.performClick(nil)
        try await fixture.wait { picker.dialogs.count == 1 && !app.choosingWorkspace && button.title != "Cancel" }
        XCTAssertTrue(app.windows.first === current)
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(current.panes.allSatisfy { !$0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertEqual(app.workspaceDefaults.string(forKey: "lastWorkspaceHost"), "prior-ssh")
    }

    func testOverviewListingNeverStartsAHelperOrAcceptsInputOnTheCatalogChannel() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let empty = fixture.root.appendingPathComponent("absent")
        let client = WorkspaceClient(helper: fixture.helper, environment: ["AKITTY_WORKSPACE_DIR": empty.path])
        for host: String? in [nil, "lab"] {
            do { _ = try await client.catalog(host: host, existingLocalOnly: true); XCTFail("Unexpected local catalog") }
            catch { XCTAssertTrue(error.localizedDescription.contains(host == nil ? "No workspaces" : "cannot use SSH")) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
        let target = try await fixture.open(layouts: true)
        let helper = fixture.helper, environment = fixture.environment
        try await Task.detached {
            let catalog = try WorkspaceConnection.existingLocalCatalog(helper: helper, environment: environment)
            XCTAssertThrowsError(try catalog.openSibling())
            XCTAssertThrowsError(try catalog.openUpdateChannel())
            XCTAssertThrowsError(try catalog.localRequest(["op": "hello"]))
            for request in [["op": "attach"], ["op": "list", "name": "other"], ["op": "subscribe_updates"]] {
                XCTAssertThrowsError(try catalog.payload(request))
            }
            _ = try catalog.features()
            let list = try JSONDecoder().decode([WorkspaceListing].self, from: catalog.payload(["op": "list"]))
            XCTAssertEqual(list.count, 1)
            XCTAssertTrue(try XCTUnwrap(list.first).attached)
        }.value
        XCTAssertTrue(target.session.acceptsLocalAgentRequests)
    }

    func testOverviewExplicitReviewOptInCreatesNewBindingsAndShowPreservesThem() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let app = fixture.app, old = try await fixture.open(layouts: true)
        let approval = try XCTUnwrap(old.session.workspaceApproval)
        old.window?.close()
        try await fixture.wait { app.windows.isEmpty && !approval.connected }
        app.showAgentOverview(nil)
        let overview = try XCTUnwrap(app.agentOverview)
        defer { overview.close() }
        let parent = try XCTUnwrap(overview.window)
        var active: TerminalView?
        for show in [false, true] {
            let picker = Picker([true], mode: .overview(show: show, review: !show), in: parent)
            defer { picker.stop() }
            overview.localWorkspacesButton.performClick(nil)
            try await fixture.wait { picker.dialogs.count == 1 && !app.choosingWorkspace }
            XCTAssertEqual(app.windows.count, 1)
            let pane = try XCTUnwrap(app.windows.first?.active)
            let current = try XCTUnwrap(pane.session.workspaceApproval)
            XCTAssertEqual(current.instance, approval.instance)
            XCTAssertNotEqual(current.attachment, approval.attachment)
            XCTAssertTrue(pane.session.acceptsLocalAgentRequests)
            if let active { XCTAssertTrue(active === pane) }
            active = pane
        }
    }

    func testOverviewCancelAndCloseInterruptAStalledCatalogWithoutDetachingTheLiveWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let app = fixture.app, live = try await fixture.open(layouts: true)
        app.showAgentOverview(nil)
        let overview = try XCTUnwrap(app.agentOverview), parent = try XCTUnwrap(overview.window)
        defer { overview.close() }
        let button = overview.localWorkspacesButton
        let daemon = fixture.daemon
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the private daemon") }
        defer { _ = daemon.resume() }
        for close in [false, true] {
            button.performClick(nil)
            try await fixture.wait { app.choosingWorkspace && button.title == "Cancel" }
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertNil(parent.attachedSheet)
            let started = ContinuousClock.now
            if close { parent.close() } else { button.performClick(nil) }
            try await fixture.wait { !app.choosingWorkspace && button.title == "Local Workspaces…" }
            XCTAssertLessThan(started.duration(to: .now), .seconds(2))
            XCTAssertNil(parent.attachedSheet)
            XCTAssertTrue(app.windows.first?.active === live)
            XCTAssertTrue(live.session.acceptsLocalAgentRequests)
        }
    }

    func testOverviewClosingPickerNeverReattachesAndShowingAClosedWindowNeedsANewChoice() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let app = fixture.app, live = try await fixture.open(layouts: true)
        app.showAgentOverview(nil)
        let overview = try XCTUnwrap(app.agentOverview), parent = try XCTUnwrap(overview.window)
        defer { overview.close() }
        let button = overview.localWorkspacesButton
        for controllerClose in [true, false] {
            app.showAgentOverview(nil)
            let picker = Picker([nil], mode: .overview(show: true), in: parent)
            defer { picker.stop() }
            button.performClick(nil)
            try await fixture.wait { picker.dialogs == ["workspace-picker-dialog"] }
            let sheet = try XCTUnwrap(parent.attachedSheet)
            if controllerClose { overview.close() } else { parent.close() }
            try await fixture.wait {
                !app.choosingWorkspace && !parent.isVisible && parent.attachedSheet == nil && !sheet.isVisible
            }
            XCTAssertTrue(app.windows.first?.active === live)
            XCTAssertTrue(live.session.acceptsLocalAgentRequests)
        }
        app.showAgentOverview(nil)
        let picker = Picker([nil], mode: .overview(show: true), in: parent)
        defer { picker.stop() }
        button.performClick(nil)
        try await fixture.wait { picker.dialogs == ["workspace-picker-dialog"] }
        let sheet = try XCTUnwrap(parent.attachedSheet)
        live.window?.close()
        try await fixture.wait { app.windows.isEmpty }
        parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await fixture.wait {
            !app.choosingWorkspace && parent.attachedSheet?.identifier?.rawValue == "overview-local-workspaces-error"
        }
        parent.endSheet(try XCTUnwrap(parent.attachedSheet), returnCode: .alertFirstButtonReturn)
        let state = try await app.workspaceClient.list(host: nil)
        XCTAssertFalse(try XCTUnwrap(state.first).attached)
        XCTAssertTrue(app.windows.isEmpty)
    }

    func testReattachBarKeepsOnlyTheOriginalWorkspaceAndRequiresFreshReviewOptIn() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let client = fixture.app.workspaceClient
        let owner = try await fixture.startReviewedProject()
        let old = try XCTUnwrap(owner.active)
        let original = try XCTUnwrap(old.session.workspacePane?.attachment)
        let id = try XCTUnwrap(original.workspaceID)
        let approval = try XCTUnwrap(old.session.workspaceApproval)
        old.send("echo $$ > original-pid; echo ready-for-disconnect\r")
        try await fixture.wait { old.snapshot?.lines.contains(where: { $0.hasPrefix("ready-for-disconnect") }) == true }
        let other = WorkspaceTarget(host: nil, name: "aaa-unrelated")
        let unused = try await client.open(other, create: true, directory: fixture.root.path, instance: nil,
                                           allowRequests: false, preferences: .init())
        unused.discard()
        original.disconnect()
        try await fixture.wait { owner.panes.allSatisfy { $0.terminal.workspaceDisconnectReported } }
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertEqual(bar.attach.title, "Reattach…")
        let initial = try await client.list(host: nil)
        XCTAssertEqual(initial.count, 2)
        XCTAssertFalse(try XCTUnwrap(initial.first { $0.workspace_id == id }).attached)
        for choices in [[false], [true, false]] {
            let picker = Picker(choices, mode: .reattach(localReview: true), in: owner.window)
            defer { picker.stop() }
            bar.attach.performClick(nil)
            try await fixture.wait {
                picker.dialogs.count == choices.count && !fixture.app.choosingWorkspace && bar.attach.title == "Reattach…"
            }
            XCTAssertTrue(fixture.app.windows.first === owner)
            XCTAssertTrue(bar.lastScreen.isEnabled)
            XCTAssertTrue(old.snapshot?.text.contains("ready-for-disconnect") == true)
        }
        let picker = Picker([true, true], mode: .reattach(localReview: false), in: owner.window)
        defer { picker.stop() }
        bar.attach.performClick(nil)
        try await fixture.wait { fixture.app.windows.count == 1 && fixture.app.windows.first !== owner }
        XCTAssertEqual(picker.dialogs, ["workspace-reconnect-dialog", "workspace-picker-dialog"])
        picker.stop()
        let current = try XCTUnwrap(fixture.app.windows.first)
        let active = try XCTUnwrap(current.active)
        XCTAssertTrue(old.isShutdown)
        XCTAssertFalse(approval.connected)
        XCTAssertEqual(current.panes.count, 5)
        XCTAssertTrue(current.panes.allSatisfy { !$0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertEqual(active.session.workspacePane?.attachment.workspaceID, id)
        try await fixture.wait { active.snapshot?.text.contains("ready-for-disconnect") == true }
        active.send("echo $$ > after-pid\r")
        let after = fixture.root.appendingPathComponent("after-pid")
        try await fixture.wait { (try? Data(contentsOf: after).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: after), try Data(contentsOf: fixture.root.appendingPathComponent("original-pid")))

        // Only a new positive selection in the second dialog enables review.
        active.session.workspacePane?.attachment.disconnect()
        try await fixture.wait { active.workspaceDisconnectReported }
        let again = Picker([true, true], mode: .reattach(localReview: true), in: current.window)
        defer { again.stop() }
        let reviewed = try await fixture.app.chooseWorkspace(.reattach(fixture.target, id: id), in: current.window)
        let renewed = try XCTUnwrap(reviewed.active?.session.workspaceApproval)
        XCTAssertEqual(renewed.instance, approval.instance)
        XCTAssertNotEqual(renewed.attachment, approval.attachment)
        XCTAssertTrue(reviewed.panes.allSatisfy { $0.terminal.session.acceptsLocalAgentRequests })
        XCTAssertNil(reviewed.window?.attachedSheet)
        let listings = try await client.list(host: nil)
        XCTAssertFalse(try XCTUnwrap(listings.first { $0.name == other.name }).attached)
    }

    func testReattachSheetsBelongToTheLastScreenAndClosingItCancelsThePicker() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let owner = try XCTUnwrap(fixture.app.windows.last)
        let bar = try XCTUnwrap(owner.workspaceBar)
        try XCTUnwrap(first.session.workspacePane?.attachment).disconnect()
        try await fixture.wait { first.workspaceDisconnectReported && bar.lastScreen.isEnabled }
        let other = try fixture.app.createTerminalWindow(headless: true)
        let live = try XCTUnwrap(other.active)
        for close in [false, true] {
            let picker = Picker(close ? [true, nil] : [nil], mode: .reattach(localReview: false), in: owner.window)
            defer { picker.stop() }
            picker.cancelTask = {
                XCTAssertNil(NSApp.modalWindow)
                XCTAssertNil(other.window?.attachedSheet)
                XCTAssertNotNil(owner.window?.attachedSheet)
                if close { owner.window?.close() }
                else { bar.cancelAttach() }
            }
            bar.attach.performClick(nil)
            try await fixture.wait { picker.dialogs.count == picker.decisions.count && !fixture.app.choosingWorkspace }
            XCTAssertFalse(live.isShutdown)
            XCTAssertTrue(other.active === live)
            if close {
                XCTAssertTrue(first.isShutdown)
                XCTAssertEqual(fixture.app.windows.count, 1)
            } else {
                XCTAssertNil(owner.window?.attachedSheet)
                XCTAssertFalse(first.isShutdown)
                XCTAssertEqual(bar.attach.title, "Reattach…")
            }
        }
        let listing = try await fixture.app.workspaceClient.list(host: nil)
        XCTAssertFalse(try XCTUnwrap(listing.first).attached)
    }

    func testReattachBarCancelsStalledListAndClosingTheOldScreenCannotOpenANewWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let owner = try XCTUnwrap(fixture.app.windows.last)
        let bar = try XCTUnwrap(owner.workspaceBar)
        try XCTUnwrap(first.session.workspacePane?.attachment).disconnect()
        try await fixture.wait { first.workspaceDisconnectReported && bar.lastScreen.isEnabled }
        let daemon = fixture.daemon
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the private daemon") }
        defer { _ = daemon.resume() }
        for close in [false, true] {
            let picker = Picker([true], mode: .reattach(localReview: false), in: owner.window)
            defer { picker.stop() }
            bar.attach.performClick(nil)
            try await fixture.wait {
                picker.dialogs == ["workspace-reconnect-dialog"] && owner.window?.attachedSheet == nil && fixture.app.choosingWorkspace
            }
            let menu = NSMenuItem(title: "Attach", action: #selector(AkittyApplication.attachPersistentWorkspace(_:)), keyEquivalent: "")
            XCTAssertFalse(fixture.app.validateMenuItem(menu))
            fixture.app.attachPersistentWorkspace(nil)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(fixture.app.choosingWorkspace)
            XCTAssertNil(NSApp.modalWindow)
            XCTAssertEqual(bar.attach.title, "Cancel")
            XCTAssertFalse(bar.lastScreen.isEnabled)
            let started = ContinuousClock.now
            if close { owner.window?.close() }
            else { bar.attach.performClick(nil) }
            try await fixture.wait { !fixture.app.choosingWorkspace }
            XCTAssertLessThan(started.duration(to: .now), .seconds(2))
            XCTAssertEqual(fixture.app.windows.count, close ? 0 : 1)
            XCTAssertTrue(fixture.app.validateMenuItem(menu))
            if !close {
                XCTAssertFalse(first.isShutdown)
                XCTAssertTrue(bar.lastScreen.isEnabled)
                XCTAssertEqual(bar.attach.title, "Reattach…")
            }
        }
    }

    func testReattachRefusesAReusedNameWithoutShowingItsPickerOrLosingTheLastScreen() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let session = first.session
        let id = try XCTUnwrap(session.workspacePane?.attachment.workspaceID)
        let owner = try XCTUnwrap(fixture.app.windows.first)
        _ = try await Task.detached { try session.endWorkspace() }.value
        try await fixture.wait { first.workspaceDisconnectReported }
        let frozen = try XCTUnwrap(first.snapshot)
        let other = try await fixture.app.workspaceClient.open(fixture.target, create: true, directory: fixture.root.path,
            instance: nil, allowRequests: false, preferences: .init())
        let replacement = try XCTUnwrap(other.sessions.first?.workspacePane?.attachment.workspaceID)
        XCTAssertNotEqual(id, replacement)
        other.discard()
        let picker = Picker([true], mode: .reattach(localReview: nil), in: owner.window)
        defer { picker.stop() }
        let bar = try XCTUnwrap(owner.workspaceBar)
        bar.attach.performClick(nil)
        try await fixture.wait { owner.window?.attachedSheet?.identifier?.rawValue == "workspace-reattach-error" }
        XCTAssertEqual(bar.attach.title, "Reattach…")
        XCTAssertTrue(bar.lastScreen.isEnabled)
        let sheet = try XCTUnwrap(owner.window?.attachedSheet)
        owner.window?.endSheet(sheet)
        try await fixture.wait { owner.window?.attachedSheet == nil }
        XCTAssertEqual(picker.dialogs, ["workspace-reconnect-dialog"])
        XCTAssertTrue(fixture.app.windows.first === owner)
        XCTAssertFalse(first.isShutdown)
        XCTAssertEqual(first.snapshot?.lines, frozen.lines)
        let listings = try await fixture.app.workspaceClient.list(host: nil)
        XCTAssertFalse(try XCTUnwrap(listings.first { $0.workspace_id == replacement }).attached)
    }

    func testReattachMenuNeverEnablesReviewFromAnotherSelectionInTheActualDialog() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let app = fixture.app, other = WorkspaceTarget(host: nil, name: "other")
        app.workspaceDefaults = fixture.defaults
        let first = try await fixture.open(layouts: true)
        let id = try XCTUnwrap(first.session.workspacePane?.attachment.workspaceID)
        first.window?.close()
        let unused = try await app.workspaceClient.open(other, create: true, directory: fixture.root.path,
            instance: nil, allowRequests: true, preferences: .init())
        unused.discard()
        let picker = Picker([true, true], mode: .menu(prefill: ""))
        defer { picker.stop() }
        picker.choose = { popup, review, window in
            XCTAssertEqual(popup.numberOfItems, 3)
            XCTAssertEqual(window.defaultButtonCell?.isEnabled, false)
            XCTAssertFalse(review.isEnabled)
            for name in [other.name, fixture.target.name] {
                let item = popup.itemArray.first { $0.title.hasPrefix(name + " ·") }
                XCTAssertNotNil(item)
                popup.select(item)
                XCTAssertTrue(popup.sendAction(popup.action, to: popup.target))
                XCTAssertEqual(window.defaultButtonCell?.isEnabled, true)
                XCTAssertTrue(review.isEnabled)
                XCTAssertEqual(review.state, .off)
                if name == other.name { review.performClick(nil); XCTAssertEqual(review.state, .on) }
            }
        }
        let attached = try await app.chooseWorkspace(.menu())
        XCTAssertEqual(attached.active?.session.workspacePane?.attachment.workspaceID, id)
        XCTAssertEqual(attached.active?.session.acceptsLocalAgentRequests, false)
        let entries = try await app.workspaceClient.list(host: nil)
        XCTAssertFalse(try XCTUnwrap(entries.first { $0.name == other.name }).attached)
    }

    func testReattachOnlyGeneralPickerRemembersTheHostWhenRevealingALiveWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let app = fixture.app, key = "lastWorkspaceHost"
        app.workspaceDefaults = fixture.defaults
        app.workspaceDefaults.set("prior-ssh", forKey: key)
        let live = try await fixture.open(layouts: true)
        let id = try XCTUnwrap(live.session.workspacePane?.attachment.workspaceID)
        for (source, mode) in [(AkittyApplication.WorkspacePickerSource.shortcuts, Picker.Mode.shortcut),
                               (.reattach(fixture.target, id: id), .reattach(localReview: false)),
                               (.menu(), .menu(prefill: "prior-ssh"))] {
            let picker = Picker([true, true], mode: mode)
            defer { picker.stop() }
            let window = try await app.chooseWorkspace(source)
            XCTAssertTrue(live === window.active)
            XCTAssertTrue(live.session.acceptsLocalAgentRequests)
            if case .menu = source { XCTAssertNil(app.workspaceDefaults.string(forKey: key)) }
            else { XCTAssertEqual(app.workspaceDefaults.string(forKey: key), "prior-ssh") }
        }
        let picker = Picker([false], mode: .menu(prefill: ""))
        defer { picker.stop() }
        do {
            _ = try await app.chooseWorkspace(.menu())
            XCTFail("Host selection was cancelled")
        } catch is CancellationError {}
    }

    func testReattachRevealsTheSameLiveWindowWithoutChangingReviewOrRetainingADuplicate() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let old = try await fixture.open(layouts: true)
        let owner = try XCTUnwrap(fixture.app.windows.first)
        let id = try XCTUnwrap(old.session.workspacePane?.attachment.workspaceID)
        let instance = try XCTUnwrap(old.session.workspaceApproval?.instance)
        old.session.workspacePane?.attachment.disconnect()
        try await fixture.wait { old.workspaceDisconnectReported }
        let live = try await fixture.open(instance: instance, allowRequests: false, layouts: true)
        XCTAssertEqual(live.session.workspacePane?.attachment.workspaceID, id)
        XCTAssertEqual(fixture.app.windows.count, 2)
        let picker = Picker([true, true], mode: .reattach(localReview: true), in: owner.window)
        defer { picker.stop() }
        try XCTUnwrap(owner.workspaceBar).attach.performClick(nil)
        try await fixture.wait { fixture.app.windows.count == 1 && old.isShutdown }
        XCTAssertTrue(fixture.app.windows.first?.active === live)
        XCTAssertFalse(live.session.acceptsLocalAgentRequests)
        XCTAssertFalse(live.session.workspaceDisconnected)
    }

    func testAttachIntentCancelsItsOwnDialogAndRejectsOverlappingPickers() async throws {
        let fixture = try Fixture()
        let previous = NSApp.delegate
        NSApp.delegate = fixture.app
        defer { fixture.shutdown(); NSApp.delegate = previous }
        let first = try await fixture.open(layouts: true)
        let initial = fixture.app.workspaceEntities().map(\.id)
        let early = Picker([])
        defer { early.stop() }
        let cancelled = Task { @MainActor in _ = try await AttachWorkspaceIntent().perform() }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("An already cancelled action must not prompt") }
        catch is CancellationError {}
        fixture.app.choosingWorkspace = true
        do { _ = try await AttachWorkspaceIntent().perform(); XCTFail("A second picker must not open") }
        catch AkittyError.core(let message) { XCTAssertTrue(message.contains("current dialog")) }
        XCTAssertTrue(fixture.app.choosingWorkspace)
        fixture.app.choosingWorkspace = false
        early.stop()
        XCTAssertEqual(early.dialogs, [])

        for decisions: [Bool?] in [[nil], [true, nil]] {
            let picker = Picker(decisions)
            defer { picker.stop() }
            let task = Task { @MainActor in _ = try await AttachWorkspaceIntent().perform() }
            picker.cancelTask = { task.cancel() }
            do { try await task.value; XCTFail("Cancellation must stop the picker") }
            catch is CancellationError {}
            XCTAssertEqual(picker.dialogs.count, decisions.count)
            XCTAssertNil(NSApp.modalWindow)
            XCTAssertFalse(fixture.app.choosingWorkspace)
            XCTAssertEqual(fixture.app.workspaceEntities().map(\.id), initial)
            XCTAssertTrue(first.session.acceptsLocalAgentRequests)
        }
        let session = first.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testAttachIntentInterruptsAStalledListAndAttach() async throws {
        _ = NSApplication.shared
        let previous = NSApp.delegate
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { NSApp.delegate = previous; try? FileManager.default.removeItem(at: root) }
        let helper = root.appendingPathComponent("relay")
        // Use a real child process and block only after the selected request
        // has arrived. No SSH server or user's daemon is involved.
        let source = #"""
        #!/usr/bin/env python3
        import json, os, pathlib, struct, sys, time
        stream = sys.stdin.buffer
        while True:
            header = stream.read(4)
            if not header:
                break
            op = json.loads(stream.read(struct.unpack(">I", header)[0]))["op"]
            if op == os.environ["STALL"]:
                pathlib.Path(os.environ["MARK"]).touch()
                time.sleep(4)
            data = {"hello": {"protocol": 1}, "list": [{"name": "build-local", "attached": False,
                    "exited": False}], "attach": {}}[op]
            reply = json.dumps(dict(version=1, ok=True, data=data)).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(reply)) + reply)
            sys.stdout.buffer.flush()
        """#
        try source.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        for name in ["list", "attach"] {
            let mark = root.appendingPathComponent(name)
            var variables = ProcessInfo.processInfo.environment
            variables["MARK"] = mark.path
            variables["STALL"] = name
            let app = AkittyApplication(workspaceClient: WorkspaceClient(helper: helper, environment: variables))
            NSApp.delegate = app
            let picker = Picker(name == "list" ? [true] : [true, true])
            defer { picker.stop() }
            let task = Task { @MainActor in _ = try await AttachWorkspaceIntent().perform() }
            for _ in 0..<250 {
                if FileManager.default.fileExists(atPath: mark.path) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: mark.path))
            XCTAssertTrue(app.choosingWorkspace)
            let start = ContinuousClock.now
            task.cancel()
            do { try await task.value; XCTFail("A cancelled exchange must not return panes") }
            catch is CancellationError {}
            XCTAssertLessThan(start.duration(to: .now), .seconds(2), "Did not interrupt stalled \(name)")
            XCTAssertFalse(app.choosingWorkspace)
            XCTAssertTrue(app.windows.isEmpty)
            XCTAssertEqual(picker.dialogs.count, picker.decisions.count)
        }
    }

    func testAttachIntentRequiresBothDialogsAndReturnsOnlyFreshTerminalOnlyPanes() async throws {
        let fixture = try Fixture()
        let previous = NSApp.delegate
        NSApp.delegate = fixture.app
        defer { fixture.shutdown(); NSApp.delegate = previous }
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        controller.perform(.newTab)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let old = fixture.app.workspaceEntities()
        XCTAssertTrue(first.session.acceptsLocalAgentRequests)
        let dialog = Picker([true, true, false, true, false, true, true])
        defer { dialog.stop() }
        let current = try await AttachWorkspaceIntent().perform()
        XCTAssertEqual(current.value?.map(\.id), old.map(\.id))
        XCTAssertTrue(first.session.acceptsLocalAgentRequests)
        XCTAssertEqual(fixture.app.windows.count, 1)
        controller.window?.close()
        let client = fixture.app.workspaceClient
        for _ in 0..<200 {
            if try await client.list(host: nil).first?.attached == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<2 {
            do { _ = try await AttachWorkspaceIntent().perform(); XCTFail("Cancelled picker must not attach") }
            catch is CancellationError {}
            XCTAssertTrue(fixture.app.windows.isEmpty)
            XCTAssertFalse(fixture.app.choosingWorkspace)
        }
        let attached = try await AttachWorkspaceIntent().perform()
        let panes = try XCTUnwrap(attached.value)
        try fixture.app.createInitialWindowIfNeeded(defaultLaunch: true, headless: true)
        XCTAssertEqual(fixture.app.windows.count, 1)
        XCTAssertEqual(panes.map(\.name), old.map(\.name))
        XCTAssertTrue(Set(panes.map(\.id)).isDisjoint(with: old.map(\.id)))
        let rows = try await fixture.list()
        XCTAssertTrue(rows.isEmpty)
        let restored = try XCTUnwrap(fixture.app.windows.last)
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.session.workspaceApproval == nil })
        XCTAssertEqual(dialog.dialogs, [
            "workspace-host-dialog", "workspace-picker-dialog", "workspace-host-dialog",
            "workspace-host-dialog", "workspace-picker-dialog", "workspace-host-dialog", "workspace-picker-dialog",
        ])
        let focus = FocusWorkspacePaneIntent()
        focus.pane = try XCTUnwrap(panes.first)
        _ = try await focus.perform()
        let active = try XCTUnwrap(restored.active)
        XCTAssertEqual(active.session.workspacePane?.id, 1)
        let session = active.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testSplitApprovalsBindToTheChosenShellAndRenewSeparatelyOnReattach() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let original = try XCTUnwrap(first.session.workspaceApproval)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        controller.perform(.split)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let second = try XCTUnwrap(controller.active)
        let sibling = try XCTUnwrap(second.session.workspaceApproval)
        try await fixture.wait { first.hasWorkspaceUpdateSource && second.hasWorkspaceUpdateSource }
        XCTAssertFalse(first.hasDirectWorkspaceUpdates, "Review must keep its own verified transport.")
        XCTAssertFalse(second.hasDirectWorkspaceUpdates)
        XCTAssertNotEqual(original.instance, sibling.instance)
        XCTAssertNotEqual(original.attachment, sibling.attachment)
        XCTAssertNotEqual(original.device, sibling.device)
        try await fixture.wait { second.poll(); return second.snapshot?.shell?.ready == true }
        let firstPath = fixture.root.appendingPathComponent("first")
        let secondPath = fixture.root.appendingPathComponent("second")
        let proof = fixture.root.appendingPathComponent("proof")
        first.send("echo $$ > first\r")
        second.send("echo $$ > second\r")
        try await fixture.wait {
            first.poll(); second.poll()
            return (try? Data(contentsOf: firstPath).isEmpty) == false
                && (try? Data(contentsOf: secondPath).isEmpty) == false
                && first.snapshot?.shell?.ready == true && second.snapshot?.shell?.ready == true
        }
        XCTAssertNotEqual(try Data(contentsOf: firstPath), try Data(contentsOf: secondPath))
        let rows = try await fixture.list()
        XCTAssertEqual(rows.compactMap { $0["workspace_pane"] as? Int }.sorted(), [1, 2])
        let pane = try XCTUnwrap(rows.first { $0["workspace_pane"] as? Int == 2 }?["pane"] as? String)
        controller.focus(first)
        let result = Task { try await fixture.send(["op": "request", "pane": pane, "request_id": "second-only",
                                                    "command": "echo $$ > proof"]) }
        try await fixture.wait { first.window?.attachedSheet != nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: proof.path))
        try await fixture.answer(second, allow: true)
        let dispatched = try await result.value
        XCTAssertEqual(dispatched["ok"] as? Bool, true, "\(dispatched)")
        try await fixture.wait { (try? Data(contentsOf: proof).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: secondPath), try Data(contentsOf: proof))
        controller.window?.close()
        XCTAssertFalse(original.connected)
        XCTAssertFalse(sibling.connected)

        let observed = try await fixture.open(instance: original.instance, allowRequests: false, layouts: true)
        let hidden = try await fixture.list()
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertEqual(fixture.app.workspaceEntities().count, 2)
        observed.window?.close()
        _ = try await fixture.open(instance: original.instance, layouts: true)
        let restored = try XCTUnwrap(fixture.app.windows.last)
        let controls = restored.panes.compactMap { $0.terminal.session.workspaceApproval }
        XCTAssertEqual(controls.map(\.instance), [original.instance, sibling.instance])
        XCTAssertNotEqual(controls[0].attachment, original.attachment)
        XCTAssertNotEqual(controls[1].attachment, sibling.attachment)
        let one = try await controls[0].receipt(id: "second-only")
        let two = try await controls[1].receipt(id: "second-only")
        XCTAssertEqual(one, "unknown")
        XCTAssertEqual(two, "dispatched")

        restored.focus(restored.panes[0].terminal)
        restored.perform(.closePane)
        let host = try XCTUnwrap(restored.window)
        let sheet = try XCTUnwrap(host.attachedSheet)
        XCTAssertEqual(sheet.defaultButtonCell?.title, "Cancel")
        host.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await fixture.wait { !restored.workspaceEditing && restored.panes.count == 1 }
        XCTAssertFalse(controls[0].connected)
        XCTAssertTrue(controls[1].connected)
        try await controls[1].check()
        let remaining = try await fixture.list()
        XCTAssertEqual(remaining.compactMap { $0["workspace_pane"] as? Int }, [2])
        host.close()
        let last = try await fixture.open(instance: sibling.instance, layouts: true)
        XCTAssertEqual(last.session.workspacePane?.id, 2)
        let lastControl = try XCTUnwrap(last.session.workspaceApproval)
        let receipt = try await lastControl.receipt(id: "second-only")
        XCTAssertEqual(receipt, "dispatched")
        let session = last.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testReplacedHelperPreservesTheShellAndRequiresFreshApproval() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let session = terminal.session
        let original = try XCTUnwrap(session.workspaceApproval)
        let before = fixture.root.appendingPathComponent("before")
        let after = fixture.root.appendingPathComponent("after")
        try await Task.detached { try session.input("echo $$ > before\r") }.value
        try await fixture.wait { (try? Data(contentsOf: before).isEmpty) == false }
        terminal.window?.close()
        try fixture.replaceHelper()

        let observe = try await fixture.open(instance: original.instance, allowRequests: false)
        XCTAssertNil(observe.session.workspaceApproval)
        observe.window?.close()
        let reattached = try await fixture.open(instance: original.instance)
        let current = try XCTUnwrap(reattached.session.workspaceApproval)
        XCTAssertEqual(current.instance, original.instance)
        XCTAssertNotEqual(current.attachment, original.attachment)
        XCTAssertFalse(original.connected)
        let panes = try await fixture.list()
        let pane = try XCTUnwrap(panes.first?["pane"] as? String)
        let request = Task { try await fixture.send(["op": "request", "pane": pane, "command": "echo $$ > after"]) }
        try await fixture.wait { reattached.window?.attachedSheet != nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: after.path))
        try await fixture.answer(reattached, allow: true)
        let reply = try await request.value
        XCTAssertEqual(reply["ok"] as? Bool, true)
        try await fixture.wait { (try? Data(contentsOf: after).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: before), try Data(contentsOf: after))
    }

    func testReviewServiceRestartRestoresOnlySummariesAndNeverReplaysWork() async throws {
        // Use the same debug build on disk and in the daemon, including
        // when the optional compatibility run supplies the v2.7.3 checkout.
        let previous = ProcessInfo.processInfo.environment["AKITTY_TEST_273_BUILD"].map { URL(fileURLWithPath: $0) }
        let fixture = try Fixture(previous: previous)
        defer { fixture.shutdown() }
        let client = fixture.app.workspaceClient
        let marker = fixture.root.appendingPathComponent("writes")
        let before = fixture.root.appendingPathComponent("initial")
        let command = "echo $$ >> writes"
        try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("daemon/session.sock").path) }
        var prefs = TerminalPreferences()
        prefs.shell = "/bin/bash"; prefs.shellIntegration = true; prefs.folderHistory = false

        func open(create: Bool = false, review: Bool) async throws -> TerminalView {
            var listing: WorkspaceListing?
            if !create {
                for _ in 0..<200 {
                    listing = try await client.list(host: nil).first
                    if listing?.attached == false { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(listing?.attached, false)
                XCTAssertNotNil(listing?.approval_instance)
                XCTAssertEqual(listing?.workspace_id == nil, previous != nil)
            }
            let opening = try await client.open(fixture.target, create: create, directory: create ? fixture.root.path : nil,
                instance: listing?.approval_instance, workspaceID: listing?.workspace_id, allowRequests: review, preferences: prefs)
            XCTAssertEqual(opening.layout == nil, previous != nil)
            let owner = try fixture.app.showWorkspaceTerminal(opening)
            let view = try XCTUnwrap(owner.active)
            try await fixture.wait { view.poll(); return view.snapshot?.shell?.ready == true }
            XCTAssertEqual(view.session.acceptsLocalAgentRequests, review)
            return view
        }
        func ask(_ id: String) async throws -> Task<[String: Any], Error> {
            let list = try await fixture.list()
            XCTAssertEqual(list.count, 1)
            let pane = try XCTUnwrap(list.first?["pane"] as? String)
            return Task {
                try await fixture.send(["op": "request", "request_id": id, "pane": pane, "command": command])
            }
        }

        let first = try await open(create: true, review: true)
        let original = try XCTUnwrap(first.session.workspaceApproval)
        fixture.service.archive.flush()
        XCTAssertEqual(fixture.service.archive.status, .off)
        XCTAssertTrue(fixture.service.historyRows().isEmpty)
        first.send("echo $$ > initial\r")
        try await fixture.wait { first.poll(); return (try? Data(contentsOf: before).isEmpty) == false && first.snapshot?.shell?.ready == true }
        let pid = try Data(contentsOf: before)
        let pending = try await ask("awaiting")
        try await fixture.wait { first.window?.attachedSheet != nil }
        first.window?.close()
        let cancelled = try await pending.value
        XCTAssertEqual(cancelled["error_code"] as? String, "cancelled")
        try fixture.replaceHelper()
        try fixture.restartService()
        XCTAssertEqual(fixture.service.archive.status, .off)
        XCTAssertTrue(fixture.service.historyRows().isEmpty)
        XCTAssertNil(try fixture.service.store.readRequestSummaries())
        let observe = try await open(review: false)
        let hidden = try await fixture.list()
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertNil(observe.session.workspaceApproval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        observe.window?.close()

        fixture.service.archive.setSaving(true)
        fixture.service.archive.flush()
        let second = try await open(review: true)
        let next = try XCTUnwrap(second.session.workspaceApproval)
        XCTAssertEqual(next.instance, original.instance)
        XCTAssertNotEqual(next.attachment, original.attachment)
        let allowed = try await ask("once")
        try await fixture.answer(second, allow: true)
        let reply = try await allowed.value
        XCTAssertEqual(reply["ok"] as? Bool, true)
        try await fixture.wait { (try? Data(contentsOf: marker)) == pid }
        second.window?.close()
        try fixture.restartService()
        let rows = fixture.service.historyRows()
        XCTAssertEqual(rows.map(\.phase), [.dispatched])
        XCTAssertFalse(fixture.service.hasActiveRequest)
        let stored = try XCTUnwrap(fixture.service.store.readRequestSummaries())
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains(command))
        let archived = try XCTUnwrap(rows.first)
        XCTAssertTrue(archived.archived)
        XCTAssertFalse(archived.pending || archived.canShow || archived.canCheck || archived.canCancel)
        XCTAssertFalse(fixture.service.showApproval(for: archived.key))
        let checked = await fixture.service.checkWorkspaceReceipt(for: archived.key)
        XCTAssertFalse(checked)
        let third = try await open(review: true)
        XCTAssertEqual(third.snapshot?.control?.agent, false)
        XCTAssertNotEqual(third.session.workspaceApproval?.attachment, next.attachment)
        let denied = try await ask("again")
        try await fixture.answer(third, allow: false)
        let refusal = try await denied.value
        XCTAssertEqual(refusal["error_code"] as? String, "denied")
        XCTAssertEqual(fixture.service.historyRows().map(\.phase), [.denied, .dispatched])
        let session = third.session
        _ = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertEqual(try Data(contentsOf: marker), pid)
        XCTAssertNil(fixture.service.failure)
    }

    func testReplacedHelperRejectsAnUnrelatedBundleBeforeCreatingAWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let path = fixture.root.appendingPathComponent("daemon/session.sock").path
        try await fixture.wait { FileManager.default.fileExists(atPath: path) }
        try fixture.replaceHelper()
        let helper = fixture.helper
        try await Task.detached {
            for other in [URL(fileURLWithPath: "/usr/bin/true"), helper.appendingPathExtension("missing")] {
                XCTAssertThrowsError(try WorkspaceConnection(localSocket: path, helper: other)) { error in
                    XCTAssertEqual(error.localizedDescription, "Cannot verify the local workspace daemon against the bundled helper.")
                }
            }
            let connection = try WorkspaceConnection(localSocket: path, helper: helper)
            XCTAssertTrue(try connection.hello())
        }.value
        let terminal = try await fixture.open(shell: "/bin/zsh")
        XCTAssertTrue(terminal.session.workspaceApproval?.connected == true)
    }

    func testRealWorkspaceRequiresIndividualReviewAndReclaimDoesNotStopCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        XCTAssertEqual(terminal.appEntityIdentifier, EntityIdentifier(for: try XCTUnwrap(fixture.app.workspaceEntities().first)))
        XCTAssertTrue(try fixture.app.terminalEntities().isEmpty)
        let list = try await fixture.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?["local_workspace"] as? String, fixture.target.name)
        XCTAssertEqual(list.first?["execution"] as? String, "request_requires_human_approval")
        XCTAssertEqual(list.first?["shell_ready"] as? Bool, true)
        let last = try await fixture.send(["op": "list", "offset": 96])
        XCTAssertEqual(last["ok"] as? Bool, true)
        let invalid = try await fixture.send(["op": "list", "offset": 97])
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        let pane = try XCTUnwrap(list.first?["pane"] as? String)
        let path = fixture.root.appendingPathComponent("proof").path
        let command = "printf x >> proof; while [ ! -e resume ]; do sleep 0.02; done; printf y >> proof"
        let review = AgentCommandRequest(sessionID: terminal.session.id, actor: "client", command: command, cwd: "/reported",
                                         workspaceName: fixture.target.name, processDirectory: "/actual")
        let prompt = AgentCommandHost.approvalAlert(review)
        XCTAssertEqual(prompt.buttons.map(\.title), ["Run Once", "Deny"])
        XCTAssertTrue(prompt.informativeText.contains(fixture.target.name))
        XCTAssertTrue(prompt.informativeText.contains("/actual"))
        let token = try fixture.service.enrollTrustedClient(name: "build").token
        let trusted = try await fixture.send(["op": "request", "pane": pane, "command": command, "trust_token": token])
        XCTAssertEqual(trusted["error_code"] as? String, "workspace_requires_human")
        XCTAssertNil(terminal.window?.attachedSheet)
        let denial = Task { try await fixture.send(["op": "request", "pane": pane, "request_id": "denied", "command": command]) }
        try await fixture.answer(terminal, allow: false)
        let denied = try await denial.value
        XCTAssertEqual(denied["error_code"] as? String, "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.agent == false }
        let allow = Task { try await fixture.send(["op": "request", "pane": pane, "request_id": "once", "command": command]) }
        try await fixture.answer(terminal, allow: true)
        let allowed = try await allow.value
        let result = try XCTUnwrap(allowed["data"] as? [String: Any], "\(allowed)")
        XCTAssertEqual(result["approval"] as? String, "human")
        XCTAssertEqual(result["accepted"] as? Bool, true)
        XCTAssertEqual(result["completion_untrusted"] as? Bool, true)
        let rows = fixture.service.historyRows()
        XCTAssertEqual(rows.map(\.phase), [.dispatched, .denied])
        XCTAssertEqual(rows.map(\.decision), ["Human · Allow", "Human · Deny"])
        XCTAssertTrue(rows.allSatisfy { !$0.canShow && !$0.canCheck && $0.kind == "Command" })
        XCTAssertFalse(String(describing: rows).contains("printf x"))
        XCTAssertFalse(String(describing: rows).contains(token))
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.agent == true && FileManager.default.fileExists(atPath: path) }
        let duplicate = try await fixture.send(["op": "request", "pane": pane, "request_id": "once", "command": command])
        XCTAssertEqual(duplicate["error_code"] as? String, "duplicate_request")
        let session = terminal.session
        do {
            try await Task.detached { try session.input("echo must-not-be-typed\r") }.value
            XCTFail("Leased workspace must reject input")
        } catch { XCTAssertTrue(error.localizedDescription.contains("reclaim")) }
        terminal.reclaimAgentControl(nil)
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.agent == false }
        try Data().write(to: fixture.root.appendingPathComponent("resume"))
        try await fixture.wait { (try? String(contentsOfFile: path, encoding: .utf8)) == "xy" }
        let events = String(decoding: try fixture.service.store.export(), as: UTF8.self)
        XCTAssertTrue(events.contains("workspace_command_approved"))
        XCTAssertTrue(events.contains("workspace_input_queued"))
        XCTAssertFalse(events.contains("printf x"))
        XCTAssertFalse(events.contains(token))
        XCTAssertNil(fixture.service.failure)
    }

    func testHistoryChecksOnlyTheOriginalWorkspaceAfterThePostDispatchAuditFails() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let archive = fixture.service.archive
        archive.start(); archive.flush(); archive.setSaving(true); archive.flush()
        let terminal = try await fixture.open()
        let instance = try XCTUnwrap(terminal.session.workspaceApproval?.instance)
        let list = try await fixture.list()
        let pane = try XCTUnwrap(list.first?["pane"] as? String)
        let request = Task { try await fixture.send(["op": "request", "pane": pane, "request_id": "check-1",
                                                    "command": "printf x >> proof"]) }
        let store = fixture.service.store
        try await fixture.wait {
            guard terminal.window?.attachedSheet != nil else { return false }
            return String(decoding: try store.export(), as: UTF8.self).contains("\"event\":\"acquired\"")
        }
        // Leave room for the durable approval (~506 bytes), then make rotation fail on the
        // following receipt. The real daemon queues input and keeps its independent record.
        let journal = store.directory.appendingPathComponent("events.jsonl")
        let blocked = store.directory.appendingPathComponent("previous.jsonl")
        let log = try FileHandle(forWritingTo: journal)
        let size = try log.seekToEnd()
        try log.write(contentsOf: Data(repeating: 10, count: store.segmentLimit - Int(size) - 640))
        try log.close()
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        try await fixture.answer(terminal, allow: true)
        let response = try await request.value
        XCTAssertEqual(response["error_code"] as? String, "outcome_unknown", "\(response)")
        try FileManager.default.removeItem(at: blocked)
        let proof = fixture.root.appendingPathComponent("proof")
        try await fixture.wait { (try? String(contentsOf: proof, encoding: .utf8)) == "x" }
        let history = AgentRequestHistoryController(service: fixture.service)
        defer { history.close() }
        history.filter.selectItem(withTitle: "Initially Unknown")
        history.refresh()
        let original = try XCTUnwrap(history.rows.first)
        XCTAssertEqual(original.phase, .unknown)
        XCTAssertEqual(archive.saved.map(\.outcome), [.unknown])
        XCTAssertTrue(original.canCheck)
        XCTAssertFalse(original.canShow)
        history.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        terminal.window?.close()
        history.refresh()
        XCTAssertFalse(history.checkButton.isEnabled)
        let off = try await fixture.open(instance: instance, allowRequests: false)
        history.refresh()
        XCTAssertFalse(history.checkButton.isEnabled)
        off.window?.close()
        let attached = try await fixture.open(instance: instance)
        XCTAssertNotEqual(attached.session.id, terminal.session.id)
        history.refresh()
        XCTAssertEqual(history.selected?.key, original.key)
        XCTAssertEqual(history.selected?.target, original.target)
        XCTAssertTrue(history.checkButton.isEnabled)
        history.checkSelected(nil)
        XCTAssertFalse(history.checkButton.isEnabled)
        try await fixture.wait { history.selected?.phase == .receipt }
        XCTAssertEqual(archive.saved.map(\.outcome), [.receipt])
        XCTAssertFalse(history.checkButton.isEnabled)
        XCTAssertTrue(history.detail.stringValue.contains("Completion is unverified"))
        let status = try await fixture.send(["op": "status", "request_id": "check-1"])
        let data = try XCTUnwrap(status["data"] as? [String: Any])
        XCTAssertEqual(data["state"] as? String, "outcome_unknown")
        XCTAssertEqual(data["workspace_receipt"] as? String, "dispatched")
        XCTAssertEqual(data["completion_untrusted"] as? Bool, true)
        XCTAssertEqual(try String(contentsOf: proof, encoding: .utf8), "x")
    }

    func testDetachAndReconnectCancelApprovalAndNeverReusePaneOrTrust() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open(shell: "/bin/zsh")
        let first = try XCTUnwrap(terminal.session.workspaceApproval)
        let listing = try await fixture.list()
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        let request = Task { try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": "closed"]) }
        try await fixture.wait { terminal.window?.attachedSheet != nil }
        let selected = try XCTUnwrap(fixture.service.historyRows().first)
        XCTAssertTrue(selected.canShow)
        terminal.window?.close()
        let response = try await request.value
        XCTAssertEqual(response["error_code"] as? String, "cancelled")
        let noRequests = try await fixture.open(instance: first.instance, allowRequests: false)
        let hidden = try await fixture.list()
        XCTAssertTrue(hidden.isEmpty)
        XCTAssertNil(noRequests.session.workspaceApproval)
        XCTAssertNil(noRequests.snapshot?.control)
        noRequests.window?.close()
        let reattached = try await fixture.open(instance: first.instance)
        let active = try XCTUnwrap(reattached.session.workspaceApproval)
        XCTAssertEqual(active.instance, first.instance)
        XCTAssertNotEqual(active.attachment, first.attachment)
        XCTAssertFalse(first.connected)
        XCTAssertEqual(reattached.snapshot?.control?.agent, false)
        let list = try await fixture.list()
        let newPane = try XCTUnwrap(list.first?["pane"] as? String)
        XCTAssertNotEqual(pane, newPane)
        XCTAssertFalse(fixture.service.showApproval(for: selected.key))
        XCTAssertEqual(fixture.service.historyRows().first?.phase, .cancelled)
        let stale = try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong"])
        XCTAssertEqual(stale["ok"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
        XCTAssertNil(fixture.service.failure)
    }

    func testClaudeAndCodexHookDecisionsIgnoreSavedApprovalsAndNeverType() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("akitty-agent").path
        let command = "touch should-not-run"
        let rules = SavedAgentApprovals(defaults: fixture.defaults)
        let input = ["session_id": "conversation-73", "hook_event_name": "PermissionRequest", "tool_name": "Bash",
                     "cwd": fixture.root.path, "tool_input": ["command": command]] as [String: Any]
        try JSONSerialization.data(withJSONObject: input).write(to: fixture.root.appendingPathComponent("prompt"))
        let start = ["session_id": "conversation-73", "hook_event_name": "SessionStart", "source": "startup"]
        try JSONSerialization.data(withJSONObject: start).write(to: fixture.root.appendingPathComponent("start"))
        let outside = try await fixture.send(["op": "decide", "agent": "claude-code", "tool": "Bash", "command": command])
        XCTAssertEqual(outside["ok"] as? Bool, false)
        for (agent, hook, allow) in [("claude-code", "claude-hook", true), ("codex", "codex-hook", false)] {
            // A preexisting rule from an ordinary terminal must not authorize this same request.
            let request = AgentRequests.PermissionRequest(agent: agent, tool: "Bash", command: command, cwd: fixture.root.path, reason: nil, canRemember: true)
            try rules.save(XCTUnwrap(request.approvalFingerprint))
            let alert = AgentRequests.decisionAlert(request, target: .localWorkspace(fixture.target.name), offerAlwaysAllow: true)
            XCTAssertEqual(alert.buttons.map(\.title), ["Allow Once", "Deny"])
            XCTAssertTrue(alert.informativeText.contains(fixture.target.name))
            let invoke = "'\(cli)' --socket '\(fixture.socket)' \(hook)"
            terminal.send("\(invoke) < start; \(invoke) < prompt > \(agent).json; touch \(agent)-done\r")
            try await fixture.wait { terminal.window?.attachedSheet != nil }
            XCTAssertEqual(fixture.service.agentSession(for: terminal.session.id)?.sessionID, "conversation-73")
            XCTAssertEqual(terminal.snapshot?.control?.agent, false)
            try await fixture.answer(terminal, allow: allow)
            try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(agent + "-done").path) }
            let contents = try Data(contentsOf: fixture.root.appendingPathComponent(agent + ".json"))
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: contents) as? [String: Any])
            let decision = ((reply["hookSpecificOutput"] as? [String: Any])?["decision"] as? [String: Any])?["behavior"] as? String
            XCTAssertEqual(decision, allow ? "allow" : "deny")
            let row = try XCTUnwrap(fixture.service.historyRows().first)
            XCTAssertEqual(row.kind, "Permission")
            XCTAssertEqual(row.phase, allow ? .allowed : .denied)
            XCTAssertFalse(row.canCheck)
            XCTAssertTrue(row.detail.contains("never sends terminal input"))
        }
        terminal.send("touch settled\r")
        try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("settled").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("should-not-run").path))
        let events = String(decoding: try fixture.service.store.export(), as: UTF8.self)
        XCTAssertTrue(events.contains("permission_allowed"))
        XCTAssertTrue(events.contains("permission_denied"))
        XCTAssertFalse(events.contains("saved_rule"))
        XCTAssertFalse(events.contains(command))
        XCTAssertEqual(rules.count, 2)
    }

    func testStaleScreenKeepsTheHostQueueAndReclaimWithoutClaimingWhoControlsInput() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let window = try XCTUnwrap(fixture.app.windows.last)
        let rows = try await fixture.list()
        let pane = try XCTUnwrap(rows.first?["pane"] as? String)
        XCTAssertEqual(rows.first?["shell_ready"] as? Bool, true)
        terminal.applySnapshot(.failure(AkittyError.core("Failed snapshot")))
        let stale = try XCTUnwrap(fixture.service.paneListings([terminal], offset: 0).first)
        XCTAssertEqual(stale["workspace_screen_stale"] as? Bool, true)
        XCTAssertEqual(stale["shell_ready"] as? Bool, false)
        XCTAssertTrue(stale["directory_untrusted"] is NSNull)
        XCTAssertEqual(stale["title_untrusted"] as? String, "Terminal")
        terminal.applySnapshot(.success(nil))
        let current = try XCTUnwrap(fixture.service.paneListings([terminal], offset: 0).first)
        XCTAssertNil(current["workspace_screen_stale"])
        XCTAssertEqual(current["shell_ready"] as? Bool, true)
        XCTAssertEqual(current["pane"] as? String, pane)
        let task = Task { try await fixture.send(["op": "request", "pane": pane,
                                                  "command": "touch wrong", "request_id": "stale-review"]) }
        try await fixture.wait {
            terminal.poll()
            return terminal.window?.attachedSheet != nil && terminal.snapshot?.control?.agent == true
        }
        let overview = AgentOverviewController(source: { [window] }, requestsEnabled: { true },
            pending: { fixture.service.pendingSummary(for: $0) }) { _, _ in }
        defer { overview.close() }
        var status: PaneStatus?
        terminal.onPaneStatus = { status = $0 }
        terminal.applySnapshot(.failure(AkittyError.core("Failed snapshot")))
        XCTAssertEqual(fixture.app.workspaceEntities().first?.state, "Stale screen")
        XCTAssertTrue(status?.display.contains("Stale screen") == true)
        XCTAssertFalse(status?.display.contains("Agent controls input") == true)
        overview.refresh()
        let row = try XCTUnwrap(overview.entries.first?.row)
        XCTAssertEqual(row.controller, "Unknown")
        XCTAssertFalse(row.agentControlled)
        XCTAssertEqual(row.attention, .approval)
        XCTAssertNotNil(row.approvalWait)
        XCTAssertEqual(row.executionEntry, "Review each request")
        overview.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(overview.reclaimButton.isEnabled)
        overview.reclaimSelected(nil)
        let result = try await task.value
        XCTAssertEqual(result["error_code"] as? String, "cancelled")
        try await fixture.wait {
            terminal.poll()
            return terminal.window?.attachedSheet == nil && terminal.snapshot?.control?.agent == false
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testReclaimAndServiceStopCancelPendingAndQueuedCommands() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let list = try await fixture.list()
        let pane = try XCTUnwrap(list.first?["pane"] as? String)
        func ask(_ id: String) async throws -> [String: Any] {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": id])
        }
        let first = Task { try await ask("one") }
        try await fixture.wait { terminal.window?.attachedSheet != nil }
        let second = Task { try await ask("two") }
        try await fixture.wait { fixture.service.pendingCount == 2 }
        let pending = fixture.service.historyRows()
        XCTAssertEqual(pending.map(\.phase), [.review, .queued])
        XCTAssertEqual(pending.map(\.canShow), [true, false])
        XCTAssertTrue(pending.allSatisfy { ($0.remaining ?? 0) > 0 })
        XCTAssertFalse(fixture.service.showApproval(for: pending[1].key))
        XCTAssertFalse(fixture.service.showApproval(for: .init(id: "one", generation: UUID())))
        XCTAssertTrue(fixture.service.showApproval(for: pending[0].key))
        terminal.reclaimAgentControl(nil)
        XCTAssertFalse(fixture.service.showApproval(for: pending[0].key))
        let r1 = try await first.value, r2 = try await second.value
        XCTAssertEqual(r1["error_code"] as? String, "cancelled")
        XCTAssertEqual(r2["error_code"] as? String, "cancelled")
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.agent == false && terminal.window?.attachedSheet == nil }
        let third = Task { try await ask("three") }
        try await fixture.wait { terminal.window?.attachedSheet != nil }
        XCTAssertFalse(fixture.service.showApproval(for: pending[0].key))
        try fixture.service.setEnabled(false)
        // A stopped server may close the socket without a reply.
        let r3 = try? await third.value
        XCTAssertNotEqual(r3?["ok"] as? Bool, true)
        try await fixture.wait {
            terminal.poll()
            return fixture.service.pendingCount == 0 && terminal.window?.attachedSheet == nil && terminal.snapshot?.control?.agent == false
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
        XCTAssertTrue(terminal.session.workspaceApproval?.connected == true)
    }

    func testEditedWorkspacePromptReturnsTheSameReadinessErrorAsAnOrdinaryPane() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let list = try await fixture.list()
        let pane = try XCTUnwrap(list.first?["pane"] as? String)
        terminal.send("echo unfinished")
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.prompt_edited == true }
        let response = try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": "edited"])
        XCTAssertEqual(response["error_code"] as? String, "shell_not_ready")
        XCTAssertNil(terminal.window?.attachedSheet)
        XCTAssertEqual(fixture.service.status(of: "edited")?["state"] as? String, "failed")
        XCTAssertTrue(terminal.session.workspaceApproval?.connected == true)
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.agent == false }
        terminal.send("\r")
        try await fixture.wait { terminal.poll(); return terminal.snapshot?.control?.prompt_edited == false }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testServingDaemonLimitFollowsReviewedPanesIntoTerminalOnlyReattachment() async throws {
        let fixture = try Fixture(constrained: true)
        defer { fixture.shutdown() }
        let owner = try await fixture.startReviewedProject()
        let catalog = try await fixture.app.workspaceClient.catalog(host: nil)
        XCTAssertEqual(catalog.capacity, "5 of 5 pane slots listed on this account. Up to 5 per workspace.")
        let id = try XCTUnwrap(catalog.entries.first?.workspace_id)
        let layout = try XCTUnwrap(owner.workspaceLayout())
        let pane = try XCTUnwrap(owner.active?.session.workspacePane)
        XCTAssertTrue(owner.panes.allSatisfy { $0.terminal.session.workspaceApproval?.connected == true })
        XCTAssertFalse(owner.canSplitWorkspaceBelow)
        XCTAssertEqual(WorkspaceDiagnostics(window: owner)?.paneLimit, 5)
        do {
            _ = try await Task.detached {
                try pane.attachment.add(relativeTo: pane.id, placement: .below, layout: layout)
            }.value
            XCTFail("A sixth pane cannot fit on this daemon.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This workspace has reached its limit of 5 panes.")
        }
        let live = try await fixture.list()
        XCTAssertEqual(live.count, 5)
        owner.window?.close()
        let restored = try await fixture.reopenProjectWithoutReview()
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.session.workspacePane?.attachment.paneLimit == 5 })
        XCTAssertFalse(restored.canSplitWorkspaceBelow)
        XCTAssertEqual(restored.workspaceLayout()?.ids, layout.ids)
        let session = try XCTUnwrap(restored.active?.session)
        XCTAssertEqual(session.workspacePane?.attachment.workspaceID, id)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testStarterCreatesDistinctLocalReviewBindingsAndReattachmentDefaultsToOff() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let owner = try await fixture.startReviewedProject()
        let views = owner.panes.map(\.terminal)
        XCTAssertEqual(views.count, 5)
        let bindings = views.compactMap(\.session.workspaceApproval)
        XCTAssertEqual(Set(bindings.map(\.instance)).count, 5)
        XCTAssertEqual(Set(bindings.map(\.device)).count, 5)
        XCTAssertTrue(views.allSatisfy { $0.session.acceptsLocalAgentRequests && $0.inputCount == 0 })
        XCTAssertTrue(views.allSatisfy { $0.snapshot?.control?.agent == false })
        let listing = try await fixture.list()
        XCTAssertEqual(listing.count, 5)
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        let request = Task {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": "starter-awaiting"])
        }
        try await fixture.wait { fixture.service.pendingCount == 1 }
        owner.window?.close()
        let cancelled = try await request.value
        XCTAssertEqual(cancelled["error_code"] as? String, "cancelled")
        XCTAssertTrue(bindings.allSatisfy { !$0.connected })
        let restored = try await fixture.reopenProjectWithoutReview()
        XCTAssertEqual(restored.panes.count, 5)
        let after = try await fixture.list()
        XCTAssertTrue(after.isEmpty)
        XCTAssertEqual(fixture.service.pendingCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testStackedRowsKeepLocalReviewBindingsThroughMovesAndSiblingClosure() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        fixture.service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        let owner = try await fixture.startReviewedProject()
        let host = try XCTUnwrap(owner.window)
        let upper = try XCTUnwrap(owner.active)
        let upperBinding = try XCTUnwrap(upper.session.workspaceApproval)
        func below(_ count: Int) async throws -> TerminalView {
            XCTAssertTrue(owner.canSplitWorkspaceBelow)
            owner.splitWorkspaceBelow()
            try await fixture.wait {
                owner.active?.poll()
                return !owner.workspaceEditing && owner.panes.count == count && owner.active?.snapshot?.shell?.ready == true
            }
            return try XCTUnwrap(owner.active)
        }
        let lower = try await below(6)
        let lowerBinding = try XCTUnwrap(lower.session.workspaceApproval)
        owner.focus(upper)
        let middle = try await below(7)
        let extra = try await below(8)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first?.panes, [1, 7, 8, 6, 2])
        XCTAssertFalse(owner.canSplitWorkspaceBelow)
        XCTAssertTrue(owner.active === extra)
        XCTAssertEqual(Set(owner.panes.compactMap { $0.terminal.session.workspaceApproval?.instance }).count, 8)
        func end(_ view: TerminalView, remaining: Int) async throws {
            owner.focus(view)
            let binding = try XCTUnwrap(view.session.workspaceApproval)
            owner.perform(.closePane)
            let sheet = try XCTUnwrap(host.attachedSheet)
            host.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try await fixture.wait { !owner.workspaceEditing && owner.panes.count == remaining && !binding.connected }
            XCTAssertFalse(owner.panes.contains { $0.terminal === view })
        }
        try await end(extra, remaining: 7)
        XCTAssertTrue(owner.active === lower)
        owner.focus(middle)
        XCTAssertTrue(owner.moveWorkspacePane(.newTab))
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 6, 2], [7], [3, 4], [5]])
        XCTAssertTrue(owner.moveWorkspacePane(.left))
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first?.panes, [1, 6, 2, 7])
        try await end(middle, remaining: 6)
        try await end(try XCTUnwrap(owner.panes.last?.terminal), remaining: 5)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 6, 2], [3, 4]])
        XCTAssertEqual(owner.workspaceLayout()?.tabs.first?.rowWeights?.map(\.count), [2, 1])
        XCTAssertTrue(upper.session.workspaceApproval === upperBinding && upperBinding.connected)
        XCTAssertTrue(lower.session.workspaceApproval === lowerBinding && lowerBinding.connected)
        let expected = fixture.root.appendingPathComponent("expected")
        let proof = fixture.root.appendingPathComponent("proof")
        lower.send("echo $$ > expected\r")
        try await fixture.wait {
            lower.poll()
            return (try? Data(contentsOf: expected).isEmpty) == false && lower.snapshot?.shell?.ready == true
        }
        owner.selectTab(at: 1)
        let rows = try await fixture.list()
        func request(_ id: Int) async throws -> [String: Any] {
            let key = try XCTUnwrap(rows.first { $0["workspace_pane"] as? Int == id }?["pane"] as? String)
            return try await fixture.send(["op": "request", "pane": key, "command": "echo $$ >> proof", "request_id": "row-\(id)"])
        }
        let deny = Task { try await request(1) }
        let allow = Task { try await request(6) }
        try await fixture.wait { fixture.service.pendingCount == 2 }
        XCTAssertNil(host.attachedSheet)
        owner.selectTab(at: 0)
        try await fixture.wait { host.attachedSheet != nil }
        let first = try XCTUnwrap(owner.active)
        XCTAssertTrue(first === upper || first === lower)
        XCTAssertFalse(owner.canSplitWorkspaceBelow)
        XCTAssertFalse(owner.moveWorkspacePane(.newTab))
        try await fixture.answer(first, allow: first === lower)
        let second = first === upper ? lower : upper
        try await fixture.wait { host.attachedSheet != nil && owner.active === second && fixture.service.pendingCount == 1 }
        try await fixture.answer(second, allow: second === lower)
        let denied = try await deny.value, allowed = try await allow.value
        XCTAssertEqual(denied["error_code"] as? String, "denied")
        XCTAssertEqual((allowed["data"] as? [String: Any])?["approval"] as? String, "human")
        try await fixture.wait { (try? Data(contentsOf: proof).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: expected), try Data(contentsOf: proof))
        let saved = try XCTUnwrap(owner.workspaceLayout())
        host.close()
        let restored = try await fixture.reopenProjectWithoutReview()
        XCTAssertEqual(restored.workspaceLayout(), saved)
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.session.workspaceApproval == nil })
        XCTAssertFalse(upperBinding.connected || lowerBinding.connected)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    func testBusyOutputKeepsPendingRequestsIsolatedUntilEachPaneIsAnswered() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let service = fixture.service
        service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        let owner = try await fixture.startReviewedProject()
        let host = try XCTUnwrap(owner.window)
        let views = owner.panes.map(\.terminal)
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [3, 4], [5]])
        XCTAssertEqual(views.compactMap { $0.session.workspacePane?.id }, [1, 2, 3, 4, 5])
        var pending = [Int]()
        service.onPendingChange = { pending.append($0) }
        let proof = fixture.root.appendingPathComponent("proof")
        let expected = fixture.root.appendingPathComponent("expected")
        let refusedPID = fixture.root.appendingPathComponent("other")
        views[0].send("echo $$ > other\r")
        views[2].send("echo $$ > expected\r")
        try await fixture.wait {
            views[0].poll(); views[2].poll()
            return [views[0], views[2]].allSatisfy { $0.snapshot?.shell?.ready == true }
                && [expected, refusedPID].allSatisfy { (try? Data(contentsOf: $0).isEmpty) == false }
        }
        XCTAssertNotEqual(try Data(contentsOf: expected), try Data(contentsOf: refusedPID))
        let listing = try await fixture.list()
        func ask(_ id: Int) async throws -> [String: Any] {
            let pane = try XCTUnwrap(listing.first { $0["workspace_pane"] as? Int == id }?["pane"] as? String)
            return try await fixture.send(["op": "request", "pane": pane, "command": "echo $$ >> proof",
                                           "request_id": "busy-\(id)"], timeout: 60)
        }
        func row(_ id: Int) -> AgentRequestHistoryRow? {
            service.historyRows().first { $0.key.id == "busy-\(id)" }
        }
        func answer(_ id: Int, on sheet: NSWindow, with title: String) throws {
            func controls(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(controls) }
            let items = controls(try XCTUnwrap(sheet.contentView))
            let labels = items.compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertTrue(labels.contains { $0.contains("Local workspace build-local · Pane \(id) on this Mac") })
            XCTAssertTrue(host.attachedSheet === sheet && owner.active === views[id - 1])
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            let buttons = items.compactMap { $0 as? NSButton }
            try XCTUnwrap(buttons.first { $0.title == title && $0.isEnabled }).performClick(nil)
        }
        func burst(_ round: Int) async throws {
            // Split the marker so that the echoed command cannot satisfy the check.
            let writers = [2, 4, 5]
            for id in writers {
                views[id - 1].send("for ((i=0;i<2048;i++)); do printf 'Input queued Permission allowed %d\\n' \"$i\"; done; "
                                   + "printf 'BUSY-%d-%d\\n' \(round) \(id)\r")
            }
            try await fixture.wait {
                for id in writers { views[id - 1].poll() }
                return writers.allSatisfy { id in
                    views[id - 1].snapshot?.lines.contains { $0.hasPrefix("BUSY-\(round)-\(id)") } == true
                }
            }
            for index in [0, 2] {
                XCTAssertFalse(views[index].snapshot?.lines.contains { $0.hasPrefix("BUSY-") } == true)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: proof.path))
        }
        owner.selectTab(at: 2)
        let first = Task { try await ask(1) }
        let third = Task { try await ask(3) }
        try await fixture.wait { row(1)?.canCancel == true && row(3)?.canCancel == true }
        try await burst(1)
        XCTAssertTrue(owner.active === views[4])
        XCTAssertNil(host.attachedSheet)
        XCTAssertEqual(owner.refreshWorkspaceSummaries(requests: service), 2)
        XCTAssertEqual(owner.tabChips[0].workspaceSummary?.mark, .pending(1))
        XCTAssertEqual(owner.tabChips[1].workspaceSummary?.mark, .pending(1))
        XCTAssertEqual(row(1)?.phase, .queued)
        XCTAssertEqual(row(3)?.phase, .queued)

        owner.selectTab(at: 0)
        try await fixture.wait { host.attachedSheet != nil && row(1)?.phase == .review }
        let sheet = try XCTUnwrap(host.attachedSheet)
        try await burst(2)
        XCTAssertEqual(row(1)?.phase, .review)
        XCTAssertEqual(row(3)?.phase, .queued)
        try answer(1, on: sheet, with: "Deny")
        let refused = try await first.value
        XCTAssertEqual(refused["error_code"] as? String, "denied")
        try await fixture.wait { host.attachedSheet == nil && row(1)?.phase == .denied }
        XCTAssertEqual(owner.refreshWorkspaceSummaries(requests: service), 1)
        XCTAssertEqual(owner.tabChips[1].workspaceSummary?.mark, .pending(1))

        owner.selectTab(at: 1)
        try await fixture.wait { host.attachedSheet != nil && row(3)?.phase == .review }
        let next = try XCTUnwrap(host.attachedSheet)
        try await burst(3)
        // Keep a visible sibling writing across the click until the original
        // shell actually creates the file. A receipt alone cannot release it.
        views[3].send("for ((i=0;i<250;i++)); do [[ -s proof ]] && break; "
                      + "printf 'WRITING-%d\\n' {1..64}; sleep 0.02; done; [[ -s proof ]] && printf 'SEEN-%s\\n' PROOF\r")
        try await fixture.wait {
            views[3].poll()
            return views[3].snapshot?.lines.contains { $0.hasPrefix("WRITING-") } == true
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: proof.path))
        XCTAssertEqual(row(1)?.phase, .denied)
        XCTAssertEqual(row(3)?.phase, .review)
        try answer(3, on: next, with: "Run Once")
        let accepted = try await third.value
        XCTAssertEqual(accepted["ok"] as? Bool, true, "\(accepted)")
        try await fixture.wait {
            views[3].poll()
            return row(3)?.phase == .dispatched && views[3].snapshot?.lines.contains { $0.hasPrefix("SEEN-PROOF") } == true
        }
        XCTAssertEqual(try Data(contentsOf: proof), try Data(contentsOf: expected))
        XCTAssertEqual(pending, [1, 2, 1, 0])
        XCTAssertEqual(owner.refreshWorkspaceSummaries(requests: service), 0)
        for (index, view) in views.enumerated() {
            let binding = try XCTUnwrap(view.session.workspaceApproval)
            let denied = try await binding.receipt(id: "busy-1")
            let queued = try await binding.receipt(id: "busy-3")
            XCTAssertEqual(denied, index == 0 ? "denied" : "unknown")
            XCTAssertEqual(queued, index == 2 ? "dispatched" : "unknown")
        }
    }

    func testTwoWorkspaceWindowsWithPaneOneRequireSeparateAnswersForTheSameCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let one = try await fixture.open(layouts: true)
        let other = WorkspaceTarget(host: nil, name: "build-other")
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/bash"
        let group = try await fixture.app.workspaceClient.open(other, create: true, directory: fixture.root.path,
            instance: nil, allowRequests: true, preferences: preferences)
        let two = try XCTUnwrap(fixture.app.showWorkspaceTerminal(group).active)
        let first = try XCTUnwrap(one.window), second = try XCTUnwrap(two.window)
        XCTAssertFalse(first === second)
        let expected = fixture.root.appendingPathComponent("expected")
        let proof = fixture.root.appendingPathComponent("proof")
        one.send("echo $$ > expected\r")
        try await fixture.wait {
            one.poll(); two.poll()
            return (try? Data(contentsOf: expected).isEmpty) == false &&
                [one, two].allSatisfy { $0.snapshot?.shell?.ready == true }
        }
        let rows = try await fixture.list()
        XCTAssertEqual(rows.compactMap { $0["workspace_pane"] as? Int }, [1, 1])
        func send(_ target: WorkspaceTarget) async throws -> [String: Any] {
            let pane = try XCTUnwrap(rows.first { $0["local_workspace"] as? String == target.name }?["pane"] as? String)
            return try await fixture.send(["op": "request", "pane": pane, "command": "echo $$ >> proof",
                                           "request_id": target.name])
        }
        let approved = Task { try await send(fixture.target) }
        let denied = Task { try await send(other) }
        try await fixture.wait { first.attachedSheet != nil && second.attachedSheet != nil }
        for (host, name) in [(first, fixture.target.name), (second, other.name)] {
            let content = try XCTUnwrap(host.attachedSheet?.contentView)
            func labels(_ view: NSView) -> [String] {
                ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
            }
            XCTAssertTrue(labels(content).contains { $0.contains("Local workspace \(name) · Pane 1 on this Mac") })
        }
        let pending = try XCTUnwrap(first.attachedSheet)
        try await fixture.answer(two, allow: false)
        let refusal = try await denied.value
        XCTAssertEqual(refusal["error_code"] as? String, "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: proof.path))
        second.close()
        XCTAssertTrue(first.attachedSheet === pending)
        XCTAssertEqual(fixture.service.pendingCount, 1)
        try await fixture.answer(one, allow: true)
        let dispatch = try await approved.value
        XCTAssertEqual(dispatch["ok"] as? Bool, true)
        try await fixture.wait { (try? Data(contentsOf: proof).isEmpty) == false }
        XCTAssertEqual(try Data(contentsOf: proof), try Data(contentsOf: expected))
        XCTAssertEqual(fixture.service.pendingCount, 0)
    }

    func testIdenticalPermissionHooksStayWithTheirFiveShellsAcrossReorderReclaimAndDetach() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        fixture.service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        let owner = try await fixture.startReviewedProject()
        let host = try XCTUnwrap(owner.window)
        let views = owner.panes.map(\.terminal), service = fixture.service
        let workspaceID = try XCTUnwrap(views.first?.session.workspacePane?.attachment.workspaceID)
        let sessionIDs = views.map(\.session.id)
        let codex: Set<Int> = [2, 4, 5]
        func agent(_ id: Int) -> String { codex.contains(id) ? "Codex" : "Claude Code" }
        func checkSheet(_ id: Int) throws {
            func items(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(items) }
            let sheet = try XCTUnwrap(host.attachedSheet)
            let controls = items(try XCTUnwrap(sheet.contentView))
            let labels = controls.compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertTrue(labels.contains("Allow \(agent(id)) to run this Bash command?"))
            XCTAssertTrue(labels.contains { $0.hasPrefix("Local workspace build-local · Pane \(id) on this Mac\n") })
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            let buttons = controls.compactMap { ($0 as? NSButton)?.title }
            XCTAssertTrue(buttons.contains("Allow Once") && !buttons.contains("Always Allow"))
        }
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("akitty-agent").path
        func file(_ name: String) -> URL { fixture.root.appendingPathComponent(name) }
        func done(_ id: Int) -> Bool { FileManager.default.fileExists(atPath: file("done-\(id)").path) }
        func output(_ id: Int) throws -> Data { try Data(contentsOf: file("answer-\(id)")) }
        func decision(_ id: Int) throws -> String {
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: output(id)) as? [String: Any])
            let hook = try XCTUnwrap(reply["hookSpecificOutput"] as? [String: Any])
            return try XCTUnwrap((hook["decision"] as? [String: Any])?["behavior"] as? String)
        }
        // Reported identity, command and directory deliberately collide.
        // Only the actual PTY and attachment distinguish repeated requests.
        let start = ["session_id": "same-id", "hook_event_name": "SessionStart", "source": "startup"]
        let prompt: [String: Any] = ["session_id": "same-id", "hook_event_name": "PermissionRequest",
                                    "tool_name": "Bash", "cwd": fixture.root.path, "tool_input": ["command": "touch wrong"]]
        try JSONSerialization.data(withJSONObject: start).write(to: file("start"))
        try JSONSerialization.data(withJSONObject: prompt).write(to: file("prompt"))
        func launch(_ id: Int) {
            let hook = codex.contains(id) ? "codex-hook" : "claude-hook"
            let invoke = "'\(cli)' --socket '\(fixture.socket)' \(hook)"
            views[id - 1].send("\(invoke) < start; \(invoke) < prompt > answer-\(id); touch done-\(id)\r")
        }
        func row(_ id: Int) -> AgentRequestHistoryRow? {
            service.historyRows().first { $0.target.hasSuffix(" · Terminal \(sessionIDs[id - 1])") }
        }
        owner.selectTab(at: 2)
        for id in 1...4 { launch(id) }
        try await fixture.wait { (1...4).allSatisfy { row($0)?.canCancel == true } }
        XCTAssertNil(host.attachedSheet)
        owner.perform(.moveTabLeft)
        XCTAssertEqual(owner.workspaceLayout()?.ids, [1, 2, 5, 3, 4])
        launch(5)
        try await fixture.wait { host.attachedSheet != nil && row(5)?.canShow == true }
        XCTAssertTrue(owner.active === views[4])
        XCTAssertEqual(service.pendingCount, 5)
        XCTAssertEqual(Set(service.historyRows().map(\.key.id)).count, 5)
        for id in 1...5 {
            let view = views[id - 1], request = try XCTUnwrap(row(id))
            XCTAssertEqual(service.agentSession(for: view.session.id)?.sessionID, "same-id")
            XCTAssertEqual(service.pendingSummary(for: view.session.id)?.count, 1)
            XCTAssertTrue(request.target.contains("build-local · Pane \(id) ·"))
            XCTAssertEqual(request.reportedAgent, agent(id))
            XCTAssertEqual(try output(id), Data())
        }
        try checkSheet(5)
        XCTAssertFalse(owner.moveWorkspacePane(.left))
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 2], [5], [3, 4]])
        try await fixture.answer(views[4], allow: false)
        try await fixture.wait { done(5) && host.attachedSheet == nil }
        XCTAssertEqual(try decision(5), "deny")
        XCTAssertEqual(row(5)?.phase, .denied)
        XCTAssertTrue((1...4).allSatisfy { !done($0) && row($0)?.canCancel == true })
        XCTAssertTrue(service.cancelQueued(for: try XCTUnwrap(row(2)?.key)))
        try await fixture.wait { done(2) }
        XCTAssertEqual(try output(2), Data())
        // Joining the tab makes the waiting pane visible. Only the original
        // request may reach its review, never the shell that just moved.
        let queued = try XCTUnwrap(row(1)?.key)
        XCTAssertTrue(owner.moveWorkspacePane(.left))
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 2, 5], [3, 4]])
        try await fixture.wait { row(1)?.canShow == true }
        XCTAssertEqual(row(1)?.key, queued)
        XCTAssertTrue(owner.active === views[0])
        XCTAssertEqual(views.map(\.session.id), sessionIDs)
        XCTAssertEqual(service.pendingCount, 3)
        try checkSheet(1)
        try await fixture.answer(views[0], allow: true)
        try await fixture.wait { done(1) && host.attachedSheet == nil }
        XCTAssertEqual(try decision(1), "allow")
        XCTAssertEqual(row(1)?.phase, .allowed)
        XCTAssertEqual(service.pendingCount, 2)

        // Either sibling can reach the sheet first. Reclaim only that
        // pane. Its neighbor must still get a separate human review.
        owner.selectTab(at: 1)
        try await fixture.wait { row(3)?.canShow == true || row(4)?.canShow == true }
        let (first, last) = row(3)?.canShow == true ? (3, 4) : (4, 3)
        try checkSheet(first)
        let previous = try XCTUnwrap(row(first)?.key)
        views[first - 1].reclaimAgentControl(nil)
        try await fixture.wait { done(first) && row(last)?.canShow == true }
        XCTAssertFalse(service.showApproval(for: previous))
        XCTAssertEqual(try output(first), Data())
        XCTAssertFalse(done(last))
        try checkSheet(last)
        XCTAssertEqual(views.map(\.inputCount), [1, 1, 1, 1, 1])
        let remaining = try XCTUnwrap(row(last)?.key)
        host.close()
        try await fixture.wait { done(last) && service.pendingCount == 0 }
        XCTAssertEqual(try output(last), Data())
        for id in [2, 3, 4] { XCTAssertEqual(row(id)?.phase, .cancelled) }
        let restored = try await fixture.reopenProjectWithoutReview()
        XCTAssertEqual(restored.active?.session.workspacePane?.attachment.workspaceID, workspaceID)
        XCTAssertEqual(restored.workspaceLayout()?.tabs.map(\.panes), [[1, 2, 5], [3, 4]])
        XCTAssertFalse(service.showApproval(for: remaining))
        XCTAssertNil(restored.window?.attachedSheet)
        XCTAssertEqual(service.historyRows().count, 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("wrong").path))
    }

    func testStalledCatalogCannotStartReviewAndOtherWritersDoNotBlockTheNamedWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let client = fixture.app.workspaceClient
        let socket = fixture.root.appendingPathComponent("daemon/session.sock").path
        try await fixture.wait { FileManager.default.fileExists(atPath: socket) }
        _ = try await client.catalog(host: nil, existingLocalOnly: true)
        let daemon = fixture.daemon
        do {
            guard daemon.suspend() else { throw AkittyError.core("Could not pause the private daemon") }
            defer { _ = daemon.resume() }
            let start = ContinuousClock.now
            do {
                _ = try await fixture.open(layouts: true, readiness: .milliseconds(150))
                XCTFail("Opened a workspace without a current catalog")
            } catch AkittyError.core(let message) {
                XCTAssertTrue(message.contains("readiness"), message)
                XCTAssertTrue(message.contains(fixture.target.name), message)
            }
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        }
        XCTAssertTrue(fixture.app.windows.isEmpty)
        let after = try await client.catalog(host: nil, existingLocalOnly: true)
        XCTAssertTrue(after.entries.isEmpty)

        let other = WorkspaceTarget(host: nil, name: "aaa-unrelated")
        let sibling = try await client.open(other, create: true, directory: fixture.root.path, instance: nil,
                                            allowRequests: false, preferences: .init())
        defer { sibling.discard() }
        let target = try await fixture.open(layouts: true)
        let approval = try XCTUnwrap(target.session.workspaceApproval)
        let rows = try await client.catalog(host: nil, existingLocalOnly: true).entries
        XCTAssertEqual(rows.first { $0.name == fixture.target.name }?.approval_instance, approval.instance)
        XCTAssertEqual(Set(rows.filter(\.attached).map(\.name)), [other.name, fixture.target.name])
        XCTAssertNil(rows.first { $0.name == other.name }?.approval_instance)
    }

    func testUnselectedReviewTabExpiresOrDetachesWithoutTakingFocusOrInput() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        let listing = try await fixture.list()
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        controller.perform(.newTab)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let selected = try XCTUnwrap(controller.active)
        XCTAssertFalse(selected === first)
        func ask(_ id: String) async throws -> [String: Any] {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": id])
        }
        fixture.service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        func phase(_ id: String) -> AgentRequestHistoryRow.Phase? {
            fixture.service.historyRows().first { $0.key.id == id }?.phase
        }
        fixture.service.minimumReviewTime = 0.1
        fixture.service.requestTimeout = 1
        let expiring = Task { try await ask("offscreen-expiry") }
        try await fixture.wait { fixture.service.pendingCount == 1 }
        XCTAssertNil(first.window)
        XCTAssertEqual(phase("offscreen-expiry"), .queued)
        XCTAssertTrue(controller.active === selected)
        XCTAssertNil(selected.window?.attachedSheet)
        first.poll()
        XCTAssertEqual(first.snapshot?.control?.agent, false)
        let expired = try await expiring.value
        XCTAssertEqual(expired["error_code"] as? String, "expired")
        XCTAssertTrue(controller.active === selected)
        XCTAssertNil(selected.window?.attachedSheet)
        XCTAssertEqual(first.snapshot?.control?.agent, false)
        XCTAssertEqual(phase("offscreen-expiry"), .expired)

        // Model a late poll that missed the entire minimum-review interval.
        // The original attachment is still present when both deadlines pass.
        fixture.service.requestTimeout = 0
        let late = try await ask("offscreen-late-poll")
        XCTAssertEqual(late["error_code"] as? String, "expired")
        XCTAssertEqual(phase("offscreen-late-poll"), .expired)
        XCTAssertEqual(fixture.service.pendingCount, 0)
        XCTAssertTrue(controller.active === selected)
        XCTAssertNil(selected.window?.attachedSheet)
        XCTAssertEqual(first.snapshot?.control?.agent, false)
        fixture.service.requestTimeout = 120
        let reviewing = Task { try await ask("offscreen-review") }
        try await fixture.wait { fixture.service.pendingCount == 1 }
        controller.selectTab(at: 0)
        let window = try XCTUnwrap(first.window)
        try await fixture.wait { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        // Losing the target while reviewing must invalidate even a late Run Once.
        controller.selectTab(at: 1)
        XCTAssertNil(first.window)
        if window.attachedSheet === sheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
        let lost = try await reviewing.value
        XCTAssertEqual(lost["error_code"] as? String, "cancelled")
        XCTAssertEqual(phase("offscreen-review"), .cancelled)
        try await fixture.wait { first.poll(); return first.snapshot?.control?.agent == false }
        XCTAssertTrue(controller.active === selected)
        let pending = Task { try await ask("offscreen-detach") }
        try await fixture.wait { fixture.service.pendingCount == 1 }
        let duplicate = try await ask("offscreen-detach")
        XCTAssertEqual(duplicate["error_code"] as? String, "duplicate_request")
        XCTAssertEqual(fixture.service.pendingCount, 1)
        XCTAssertTrue(controller.active === selected)
        let approval = try XCTUnwrap(first.session.workspaceApproval)
        let past = approval.scope(timeout: 0)
        XCTAssertEqual(approval.status(of: past), .expired)
        XCTAssertThrowsError(try approval.check(past)) { XCTAssertTrue($0 is WorkspaceApproval.Expired) }
        controller.window?.close()
        let cancelled = try await pending.value
        XCTAssertEqual(cancelled["error_code"] as? String, "cancelled")
        XCTAssertEqual(phase("offscreen-detach"), .cancelled)
        XCTAssertEqual(approval.status(of: past), .invalidated)
        XCTAssertThrowsError(try approval.check(past)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(fixture.service.pendingCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testSharedWriterDeadlineRetiresAllPanesAndQueuedInputBeforeFreshAttach() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let reviewed = try XCTUnwrap(fixture.app.windows.last)
        let listing = try await fixture.list()
        let target = try XCTUnwrap(listing.first?["pane"] as? String)
        reviewed.perform(.newTab)
        try await fixture.wait { !reviewed.workspaceEditing && reviewed.panes.count == 2 }
        let client = fixture.app.workspaceClient
        let project = WorkspaceTarget(host: nil, name: "unreviewed")
        let group = try await client.open(project, create: true, directory: fixture.root.path, instance: nil,
                                          allowRequests: false, preferences: .init(), starter: .three)
        let plain = try fixture.app.showWorkspaceTerminal(group)
        let windows = [reviewed, plain]
        let views = windows.flatMap { $0.panes.map(\.terminal) }
        XCTAssertEqual(views.count, 5)
        try await fixture.wait { views.allSatisfy { $0.workspaceDisplayState == .notifications } }
        let tabs = windows.map { $0.workspaceLayout() }
        let ids = try views.map { try XCTUnwrap($0.session.workspacePane?.attachment.workspaceID) }
        func note(_ index: Int) -> URL { fixture.root.appendingPathComponent("order-\(index)") }
        func send(_ action: String, to terminals: [TerminalView]) {
            for (index, pane) in terminals.enumerated() {
                pane.send("printf \(action) >> '\(note(index).path)'; printf '\\n\(action)-PID-%s!\\n' \"$$\"\r")
            }
        }
        func pids(_ action: String, _ terminals: [TerminalView]) -> [Int] {
            let prefix = "\(action)-PID-"
            return terminals.compactMap { pane in
                guard let line = pane.snapshot?.lines.last(where: { $0.hasPrefix(prefix) }) else { return nil }
                return Int(line.dropFirst(prefix.count).prefix(while: \.isNumber))
            }
        }
        send("A", to: views)
        try await fixture.wait { pids("A", views).count == views.count }
        let originals = pids("A", views)
        XCTAssertEqual(Set(originals).count, views.count)
        XCTAssertNil(first.window)
        fixture.service.requestTimeout = fixture.service.minimumReviewTime + 5
        let waiting = Task {
            try await fixture.send(["op": "request", "pane": target, "command": "touch wrong", "request_id": "held"])
        }
        defer { waiting.cancel() }
        try await fixture.wait { fixture.service.pendingApprovalCount == 1 }
        let request = try XCTUnwrap(fixture.service.historyRows().first)

        // A control failure can retire the reviewed writer first. The relay
        // has its own 20-second frame timeout. Use a direct read alongside
        // both writers to exercise the Swift 25-second fallback as well.
        let direct = try WorkspaceConnection(localSocket: fixture.root.appendingPathComponent("daemon/session.sock").path,
                                             helper: fixture.helper)
        defer { direct.disconnect() }
        let daemon = fixture.daemon
        guard daemon.suspend() else { throw AkittyError.core("Could not pause the test daemon") }
        var paused = true
        defer { if paused { _ = daemon.resume() } }
        let began = ContinuousClock.now
        let probe = Task {
            await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        _ = try direct.features()
                        continuation.resume(returning: "Unexpected response")
                    } catch { continuation.resume(returning: error.localizedDescription) }
                }
            }
        }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await fixture.wait { views.allSatisfy { $0.workspaceDisplayState == .stale } }
        XCTAssertTrue(windows.allSatisfy { $0.window?.attachedSheet == nil })
        // These writes are behind the blocked snapshots. Nothing already
        // sent to a peer can be assumed to have been cancelled.
        let counts = views.map(\.inputCount)
        send("B", to: views)
        XCTAssertEqual(views.map(\.inputCount), counts.map { $0 + 1 })
        XCTAssertTrue(views.allSatisfy { $0.workspaceCounters.queueRejections == 0 && !$0.session.workspaceDisconnected })
        let expired = try await waiting.value
        XCTAssertEqual(expired["error_code"] as? String, "expired")
        XCTAssertFalse(fixture.service.showApproval(for: request.key))
        while !views.allSatisfy(\.workspaceDisconnectReported), began.duration(to: .now) < .seconds(32) {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(began.duration(to: .now), .seconds(19))
        XCTAssertTrue(views.allSatisfy { $0.workspaceDisconnectReported && !$0.hasWorkspaceUpdateSource })
        XCTAssertTrue(windows.flatMap(\.tabChips).allSatisfy { $0.workspaceSummary?.mark == .disconnected })
        XCTAssertEqual(pids("A", views), originals)
        XCTAssertEqual(fixture.service.pendingApprovalCount, 0)
        let result = await probe.value
        XCTAssertTrue(result.contains("Workspace request timed out"), result)
        XCTAssertGreaterThanOrEqual(began.duration(to: .now), .seconds(24))
        XCTAssertFalse(direct.isConnected)
        guard daemon.resume() else { throw AkittyError.core("Could not resume the test daemon") }
        paused = false

        let targets = [fixture.target, project]
        var available = [WorkspaceListing]()
        for _ in 0..<60 {
            available = try await client.list(host: nil)
            if available.count == 2 && available.allSatisfy({ !$0.attached }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(available.count, 2)
        XCTAssertTrue(available.allSatisfy { !$0.attached && !$0.exited })
        windows.forEach { $0.window?.close() }
        var fresh = [TerminalView]()
        for (index, target) in targets.enumerated() {
            let entry = try XCTUnwrap(available.first { $0.name == target.name })
            let reopening = try await client.open(target, create: false, directory: nil, instance: entry.approval_instance,
                                                   workspaceID: entry.workspace_id, allowRequests: false, preferences: .init())
            let owner = try fixture.app.showWorkspaceTerminal(reopening)
            XCTAssertEqual(owner.workspaceLayout(), tabs[index])
            fresh += owner.panes.map(\.terminal)
        }
        try await fixture.wait { fresh.allSatisfy { $0.workspaceDisplayState == .notifications } }
        XCTAssertEqual(fresh.compactMap { $0.session.workspacePane?.attachment.workspaceID }, ids)
        XCTAssertTrue(fresh.allSatisfy { !$0.session.acceptsLocalAgentRequests && $0.session.workspaceApproval == nil })
        XCTAssertTrue(Set(views.map { $0.session.id }).isDisjoint(with: fresh.map { $0.session.id }))
        send("C", to: fresh)
        try await fixture.wait { pids("C", fresh).count == fresh.count }
        XCTAssertEqual(pids("C", fresh), originals)
        for index in fresh.indices { XCTAssertEqual(try String(contentsOf: note(index), encoding: .utf8), "AC") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
        XCTAssertFalse(fixture.service.showApproval(for: request.key))
    }

    func testWorkspacePaneLabelSaveCannotAnswerWaitingSiblingReview() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        let host = try XCTUnwrap(controller.window)
        fixture.service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        let listing = try await fixture.list()
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        controller.perform(.split)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let second = try XCTUnwrap(controller.focusedTerminal)
        controller.editWorkspacePaneLabel()
        let editor = try XCTUnwrap(controller.paneLabelEditor)
        editor.field.stringValue = "Server logs"
        let pending = Task { try await fixture.send(["op": "request", "pane": pane, "request_id": "separate-sheet",
                                                     "command": "touch wrong"]) }
        try await fixture.wait { fixture.service.historyRows().first?.canCancel == true }
        XCTAssertTrue(host.attachedSheet === editor.prompt.window)
        XCTAssertTrue(controller.focusedTerminal === second)
        host.endSheet(editor.prompt.window, returnCode: .alertFirstButtonReturn)
        try await fixture.wait { fixture.service.historyRows().first?.phase == .review && host.attachedSheet != nil }
        XCTAssertTrue(controller.focusedTerminal === first)
        XCTAssertNil(controller.labelTarget)
        XCTAssertNil(fixture.app.workspacePaneLabels.label(for: first.session))
        XCTAssertEqual(fixture.app.workspacePaneLabels.label(for: second.session), "Server logs")
        XCTAssertFalse(controller.tabChips[0].label.contains("Server logs"))
        try await fixture.answer(first, allow: false)
        let denied = try await pending.value
        XCTAssertEqual(denied["error_code"] as? String, "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testHistoryCancelsOnlyTheSelectedWaitingWorkspaceRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let service = fixture.service
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        let listing = try await fixture.list()
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        controller.perform(.newTab)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let selected = try XCTUnwrap(controller.active)
        func ask(_ id: String) async throws -> [String: Any] {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": id])
        }
        let kept = Task { try await ask("keep-first") }
        try await fixture.wait { service.historyRows().first?.canCancel == true }
        let cancelled = Task { try await ask("cancel-second") }
        try await fixture.wait { service.historyRows().count(where: \.canCancel) == 2 }
        XCTAssertEqual(controller.refreshWorkspaceSummaries(requests: service), 2)
        XCTAssertEqual(controller.tabChips[0].workspaceSummary?.mark, .pending(2))
        XCTAssertTrue(controller.tabChips[0].toolTip?.contains("Pane 1, 2 pending reviews") == true)
        XCTAssertFalse(controller.tabChips[0].toolTip?.contains("touch wrong") == true)
        XCTAssertNil(controller.tabChips[1].workspaceSummary)
        let background = controller.tabs.tabViewItems[0]
        let menu = controller.tabMenu(for: background)
        let move = try XCTUnwrap(menu.item(withTitle: "Move Tab Right"))
        menu.performActionForItem(at: menu.index(of: move))
        XCTAssertTrue(controller.tabs.tabViewItems[1] === background)
        XCTAssertTrue(controller.active === selected)
        XCTAssertNil(first.window)
        XCTAssertEqual(controller.refreshWorkspaceSummaries(requests: service), 2)
        XCTAssertEqual(controller.tabChips[1].workspaceSummary?.mark, .pending(2))
        XCTAssertNil(controller.tabChips[0].workspaceSummary)
        let history = AgentRequestHistoryController(service: service)
        defer { history.close() }
        history.refresh()
        XCTAssertEqual(history.rows.map(\.key.id), ["keep-first", "cancel-second"])
        history.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let key = try XCTUnwrap(history.selected?.key)
        XCTAssertTrue(history.cancelButton.isEnabled)
        XCTAssertFalse(history.showButton.isEnabled || history.checkButton.isEnabled)
        XCTAssertFalse(service.cancelQueued(for: .init(id: key.id, generation: UUID())))
        history.cancelSelected(nil)
        XCTAssertEqual(history.selected?.phase, .cancelling)
        XCTAssertFalse(history.cancelButton.isEnabled)
        XCTAssertFalse(service.cancelQueued(for: key))
        let reply = try await cancelled.value
        XCTAssertEqual(reply["error_code"] as? String, "cancelled")
        XCTAssertFalse(service.cancelQueued(for: key))
        XCTAssertEqual(service.pendingCount, 1)
        XCTAssertEqual(service.status(of: "keep-first")?["queue_position"] as? Int, 0)
        XCTAssertEqual(controller.refreshWorkspaceSummaries(requests: service), 1)
        XCTAssertEqual(controller.tabChips[1].workspaceSummary?.mark, .pending(1))
        XCTAssertNil(controller.tabChips[0].workspaceSummary)
        XCTAssertTrue(controller.active === selected)
        XCTAssertNil(selected.window?.attachedSheet)
        first.poll()
        XCTAssertEqual(first.snapshot?.control?.agent, false)
        history.refresh()
        XCTAssertEqual(history.selected?.key, key)
        XCTAssertEqual(history.selected?.phase, .cancelled)
        let events = String(decoding: try service.store.export(), as: UTF8.self)
            .split(separator: "\n").filter { $0.contains("cancel-second") }
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events.first?.contains("request_cancelled") == true)

        // The cached row must be powerless once the request is presented.
        history.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(history.cancelButton.isEnabled)
        controller.selectTab(at: 1)
        try await fixture.wait { first.window?.attachedSheet != nil }
        XCTAssertFalse(controller.canMoveSelectedTab(.moveTabLeft))
        history.cancelSelected(nil)
        XCTAssertEqual(history.selected?.phase, .review)
        XCTAssertFalse(history.cancelButton.isEnabled)
        XCTAssertTrue(history.showButton.isEnabled)
        try await fixture.answer(first, allow: false)
        let denied = try await kept.value
        XCTAssertEqual(denied["error_code"] as? String, "denied")
        XCTAssertEqual(service.pendingCount, 0)
        let duplicate = try await ask("cancel-second")
        XCTAssertEqual(duplicate["error_code"] as? String, "duplicate_request")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testCancellingTheHeadLeavesTheWindowAndNextWorkspaceRequestAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let service = fixture.service
        service.cooldownInterval = 60
        let terminal = try await fixture.open()
        let window = try XCTUnwrap(terminal.window)
        let listing = try await fixture.list()
        let pane = try XCTUnwrap(listing.first?["pane"] as? String)
        let unrelated = NSAlert()
        unrelated.messageText = "Other sheet"
        unrelated.beginSheetModal(for: window) { _ in }
        defer { if window.attachedSheet === unrelated.window { window.endSheet(unrelated.window) } }
        func ask(_ id: String) async throws -> [String: Any] {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": id])
        }
        let head = Task { try await ask("head") }
        try await fixture.wait { service.historyRows().first?.canCancel == true }
        let next = Task { try await ask("next") }
        try await fixture.wait { service.historyRows().count(where: \.canCancel) == 2 }
        let history = AgentRequestHistoryController(service: service)
        defer { history.close() }
        let panel = try XCTUnwrap(history.window)
        panel.setContentSize(panel.minSize)
        history.showWindow(nil)
        history.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(history.checkButton.nextKeyView === history.cancelButton)
        XCTAssertTrue(history.cancelButton.nextKeyView === history.showButton)
        XCTAssertGreaterThanOrEqual(history.cancelButton.frame.width, history.cancelButton.fittingSize.width)
        XCTAssertEqual(history.selected?.key.id, "head")
        history.cancelButton.performClick(nil)
        let result = try await head.value
        XCTAssertEqual(result["error_code"] as? String, "cancelled")
        try await fixture.wait { history.selected?.phase == .cancelled }
        XCTAssertEqual(history.selected?.key.id, "head")
        XCTAssertFalse(history.cancelButton.isEnabled)
        XCTAssertEqual(service.status(of: "next")?["queue_position"] as? Int, 0)
        XCTAssertTrue(window.attachedSheet === unrelated.window)
        terminal.poll()
        XCTAssertEqual(terminal.snapshot?.control?.agent, false)
        window.endSheet(unrelated.window)
        try await fixture.wait { window.attachedSheet !== unrelated.window && window.attachedSheet != nil }
        try await fixture.answer(terminal, allow: false)
        let response = try await next.value
        XCTAssertEqual(response["error_code"] as? String, "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testCancellingAQueuedPermissionReturnsNoHookAnswer() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        controller.perform(.newTab)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("akitty-agent").path
        let input: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Bash",
                                    "tool_input": ["command": "touch wrong"]]
        try JSONSerialization.data(withJSONObject: input).write(to: fixture.root.appendingPathComponent("prompt"))
        first.send("'\(cli)' --socket '\(fixture.socket)' claude-hook < prompt > answer; touch done\r")
        try await fixture.wait { fixture.service.historyRows().first?.canCancel == true }
        let row = try XCTUnwrap(fixture.service.historyRows().first)
        XCTAssertEqual(row.kind, "Permission")
        XCTAssertTrue(fixture.service.cancelQueued(for: row.key))
        try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("done").path) }
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("answer")), Data())
        XCTAssertEqual(fixture.service.historyRows().first?.phase, .cancelled)
        XCTAssertNil(controller.window?.attachedSheet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testDaemonReplacementRetiresEveryTabAndRequiresANewReviewForTheSameName() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let first = try await fixture.open(layouts: true)
        let controller = try XCTUnwrap(fixture.app.windows.last)
        controller.perform(.split)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 2 }
        controller.perform(.newTab)
        try await fixture.wait { !controller.workspaceEditing && controller.panes.count == 3 }
        let views = controller.panes.map(\.terminal)
        try await fixture.wait {
            views.allSatisfy { $0.hasWorkspaceUpdateSource && $0.snapshot?.shell?.ready == true }
        }
        let oldID = try XCTUnwrap(first.session.workspacePane?.attachment.workspaceID)
        let oldReview = try XCTUnwrap(first.session.workspaceApproval)
        let label = "private review note"
        try fixture.app.workspacePaneLabels.set(label, for: XCTUnwrap(WorkspacePaneLabels.Key(first.session)))
        XCTAssertEqual(fixture.app.workspacePaneLabels.label(for: first.session), label)
        XCTAssertTrue(fixture.app.workspaceEntities().allSatisfy { !$0.summary.contains(label) })
        let intents = fixture.app.workspaceEntities().map(\.id)
        XCTAssertEqual(intents.count, 3)
        let rows = try await fixture.list()
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self).contains(label))
        let oldPane = try XCTUnwrap(rows.first { $0["workspace_pane"] as? Int == 1 }?["pane"] as? String)
        func ask(_ pane: String, _ id: String) async throws -> [String: Any] {
            try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong", "request_id": id])
        }
        fixture.service.revealApprovalPane = { [weak app = fixture.app] view in app?.revealTerminal(view) }
        let active = Task { try await ask(oldPane, "reviewing") }
        try await fixture.wait { fixture.service.pendingCount == 1 }
        XCTAssertEqual(fixture.service.pendingSummary(for: first.session.id)?.count, 1)
        XCTAssertEqual(fixture.service.historyRows().first?.phase, .queued)
        XCTAssertNil(controller.window?.attachedSheet)
        XCTAssertEqual(controller.active?.session.workspacePane?.id, 3)
        XCTAssertEqual(first.snapshot?.control?.agent, false)
        controller.selectTab(at: 0)
        try await fixture.wait { first.window?.attachedSheet != nil }
        XCTAssertTrue(controller.active === first)
        let queued = Task { try await ask(oldPane, "waiting") }
        try await fixture.wait { fixture.service.pendingCount == 2 }
        let requests = fixture.service.historyRows()
        XCTAssertFalse(requests.contains { $0.target.contains(label) })
        XCTAssertEqual(requests.map(\.phase), [.review, .queued])
        fixture.daemon.terminate()
        fixture.daemon.waitUntilExit()
        try await fixture.wait {
            fixture.service.pendingCount == 0 && first.window?.attachedSheet == nil && views.allSatisfy {
                $0.workspaceDisplayState == .disconnected && !$0.hasWorkspaceUpdateSource && !$0.pollsAtDisplayRate
            }
        }
        for task in [active, queued] {
            let result = try await task.value
            XCTAssertEqual(result["error_code"] as? String, "cancelled")
        }
        XCTAssertTrue(views.allSatisfy { $0.snapshot != nil && $0.session.workspaceApproval?.connected == false })
        XCTAssertTrue(fixture.app.workspaceEntities().isEmpty)
        let disconnected = try await fixture.list()
        XCTAssertTrue(disconnected.isEmpty)
        controller.window?.close()

        // Reuse the same socket path, workspace name and numeric pane ID.
        // Both listing identity and review instance must still match.
        try fixture.startDaemon()
        let replacement = try await fixture.open(layouts: true)
        let newID = try XCTUnwrap(replacement.session.workspacePane?.attachment.workspaceID)
        let newReview = try XCTUnwrap(replacement.session.workspaceApproval)
        XCTAssertNotEqual(newID, oldID)
        XCTAssertNotEqual(newReview.instance, oldReview.instance)
        XCTAssertEqual(replacement.session.workspacePane?.id, 1)
        XCTAssertNil(fixture.app.workspacePaneLabels.label(for: replacement.session))
        XCTAssertTrue(fixture.daemon.isRunning)
        replacement.window?.close()
        let client = fixture.app.workspaceClient
        for _ in 0..<100 {
            if try await client.list(host: nil).first?.attached == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for (identity, instance) in [(oldID, oldReview.instance), (oldID, newReview.instance), (newID, oldReview.instance)] {
            do {
                let stale = try await client.open(fixture.target, create: false, directory: nil, instance: instance,
                    workspaceID: identity, allowRequests: true, preferences: .init())
                stale.discard()
                XCTFail("A stale selection opened a new approval workspace.")
            } catch AkittyError.core(let message) { XCTAssertTrue(message.contains("List workspaces again"), message) }
        }
        let fresh = try await fixture.open(instance: newReview.instance, layouts: true)
        let available = try await fixture.list()
        let current = try XCTUnwrap(available.first?["pane"] as? String)
        XCTAssertNotEqual(current, oldPane)
        for id in intents { XCTAssertThrowsError(try fixture.app.resolveWorkspaceIntent(id)) }
        for row in requests {
            XCTAssertFalse(fixture.service.showApproval(for: row.key))
            XCTAssertFalse(fixture.service.cancelQueued(for: row.key))
        }
        let stale = try await ask(oldPane, "stale")
        XCTAssertEqual(stale["ok"] as? Bool, false)
        XCTAssertNil(fresh.window?.attachedSheet)
        XCTAssertEqual(fixture.service.pendingCount, 0)
        let review = Task { try await ask(current, "fresh") }
        try await fixture.answer(fresh, allow: false)
        let result = try await review.value
        XCTAssertEqual(result["error_code"] as? String, "denied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testExpiredReviewReleasesInputAndHelperExitCancelsTheNextReview() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let terminal = try await fixture.open()
        let list = try await fixture.list()
        let pane = try XCTUnwrap(list.first?["pane"] as? String)
        fixture.service.minimumReviewTime = 0.1
        fixture.service.requestTimeout = 1
        let expired = Task { try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong"]) }
        try await fixture.wait { terminal.window?.attachedSheet != nil }
        let reply = try await expired.value
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["error_code"] as? String, "expired")
        XCTAssertEqual(fixture.service.historyRows().first?.phase, .expired)
        try await fixture.wait { terminal.poll(); return terminal.window?.attachedSheet == nil && terminal.snapshot?.control?.agent == false }
        XCTAssertTrue(terminal.session.workspaceApproval?.connected == true)
        fixture.service.requestTimeout = 120
        let interrupted = Task { try await fixture.send(["op": "request", "pane": pane, "command": "touch wrong"]) }
        try await fixture.wait { terminal.window?.attachedSheet != nil }
        fixture.daemon.terminate()
        fixture.daemon.waitUntilExit()
        try await fixture.wait { terminal.session.workspaceDisconnected && terminal.window?.attachedSheet == nil }
        let failed = try await interrupted.value
        XCTAssertEqual(failed["error_code"] as? String, "cancelled")
        let remaining = try await fixture.list()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("wrong").path))
    }

    func testLocalApprovalRefusesRemoteTargetOldProtocolAndUnintegratedShell() async throws {
        let fixture = try Fixture()
        defer { fixture.shutdown() }
        let target = fixture.target, helper = fixture.helper, environment = fixture.environment
        let session = try await fixture.open()
        let instance = try XCTUnwrap(session.session.workspaceApproval?.instance)
        let checks = try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: environment)
            var refused = 0
            do { _ = try connection.localRequest(["op": "check"]) } catch { refused += 1 }
            do {
                _ = try WorkspaceApproval.open(WorkspaceTarget(host: "workbox", name: target.name), instance: instance,
                                               allowRequests: true, preferences: TerminalPreferences(), directory: nil, helper: helper, environment: environment)
            } catch { refused += 1 }
            var preferences = TerminalPreferences()
            preferences.shellIntegration = false
            do {
                _ = try WorkspaceApproval.open(WorkspaceTarget(host: nil, name: "disabled"), instance: nil,
                                               allowRequests: true, preferences: preferences, directory: nil, helper: helper, environment: environment)
            } catch { refused += 1 }
            return refused
        }.value
        XCTAssertEqual(checks, 3)
        let row = AgentOverviewRow(sessionID: session.session.id, snapshot: session.snapshot, requestsEnabled: true, workspace: target)
        XCTAssertTrue(row.title.contains(target.name))
        XCTAssertEqual(row.executionEntry, "Review each request")
        let lost = AgentOverviewRow(sessionID: session.session.id, snapshot: session.snapshot, requestsEnabled: true, workspace: target, disconnected: true)
        XCTAssertEqual(lost.state, "Disconnected")
        XCTAssertFalse(lost.agentControlled)
    }
}
