import AppKit
import AppIntents
import CoreTransferable
import UniformTypeIdentifiers
import XCTest
@testable import AkittyKit

extension WorkspaceCatalog {
    static func fixture(_ rows: [[String: Any]], legacy: Bool = false, remote: Bool = false) throws -> WorkspaceCatalog {
        let hello: [String: Any] = legacy ? ["protocol": 1] : [
            "protocol": 1, "workspace_layouts": true, "workspace_ids": true, "local_approval": true,
            "pane_limit": 8, "pty_limit": 32,
        ]
        let decoder = JSONDecoder()
        let features = try decoder.decode(WorkspaceConnection.Features.self, from: JSONSerialization.data(withJSONObject: hello))
        let entries = try decoder.decode([WorkspaceListing].self, from: JSONSerialization.data(withJSONObject: rows))
        return try WorkspaceCatalog(entries: entries, features: features, remote: remote)
    }
}

final class WorkspaceTests: XCTestCase {
    private func catalog(_ rows: [[String: Any]], legacy: Bool = false, remote: Bool = false) throws -> WorkspaceCatalog {
        try WorkspaceCatalog.fixture(rows, legacy: legacy, remote: remote)
    }

    func testPickerValidatesIdentityCapacityAndActivityWithoutGuessingLegacyState() throws {
        let old: [String: Any] = ["name": "old", "attached": false, "exited": false]
        let legacy = try catalog([old], legacy: true)
        XCTAssertEqual(legacy.entries.first?.pickerTitle, "old · 1 pane · Detached")
        XCTAssertTrue(legacy.capacity.contains("by name"))
        let row: [String: Any] = ["name": "work", "attached": true, "exited": true, "pane_count": 3,
                                  "workspace_id": String(repeating: "a", count: 64), "idle_seconds": 121]
        let current = try catalog([row])
        let id = String(repeating: "a", count: 64)
        XCTAssertEqual(try current.originalWorkspace(named: "work", id: id).workspace_id, id)
        XCTAssertThrowsError(try current.originalWorkspace(named: "work", id: String(repeating: "b", count: 64)))
        XCTAssertThrowsError(try current.originalWorkspace(named: "elsewhere", id: id))
        XCTAssertThrowsError(try catalog([]).originalWorkspace(named: "work", id: id))
        XCTAssertThrowsError(try legacy.originalWorkspace(named: "old", id: id))
        XCTAssertEqual(current.entries.first?.pickerTitle, "work · 3 panes · Exited · Attached · Activity 2m ago")
        XCTAssertTrue(current.capacity.contains("3 of 32"))
        var other = row
        other["name"] = "other"
        XCTAssertThrowsError(try catalog([row, other]))
        XCTAssertThrowsError(try catalog([old]))
        XCTAssertThrowsError(try catalog([row], legacy: true))
        other["unavailable"] = true
        XCTAssertEqual(try catalog([other]).entries.first?.pickerTitle, "other · 3 panes · Unavailable")
        XCTAssertThrowsError(try catalog([other]).originalWorkspace(named: "other", id: id))
        for (key, value) in [("workspace_id", "wrong" as Any), ("approval_instance", "wrong"), ("pane_count", 9),
                             ("pane_count", 0), ("idle_seconds", -1), ("name", "wrong\nname")] {
            var invalid = row
            invalid[key] = value
            XCTAssertThrowsError(try catalog([invalid]))
        }
        other["approval_instance"] = String(repeating: "f", count: 64)
        XCTAssertThrowsError(try catalog([other], remote: true))
        XCTAssertThrowsError(try catalog((0...4).map { index in
            var item = row
            item["name"] = "test\(index)"
            item["workspace_id"] = String(repeating: String(index), count: 64)
            item["pane_count"] = 8
            return item
        }))
    }

    @MainActor func testPickerRequiresAChoiceAndNeverCarriesAnOptInBetweenEntries() throws {
        typealias Form = AkittyApplication.WorkspaceAttachmentForm
        func row(_ name: String, id: String, review: Bool = true, unavailable: Bool = false) -> [String: Any] {
            var data: [String: Any] = ["name": name, "attached": false, "exited": false, "unavailable": unavailable,
                                       "pane_count": 1, "workspace_id": String(repeating: id, count: 64)]
            if review { data["approval_instance"] = String(repeating: id, count: 64) }
            return data
        }
        let first = row("first", id: "1")
        let second = row("second", id: "2")
        let plain = row("plain", id: "3", review: false)
        let offline = row("offline", id: "4", unavailable: true)
        let catalog = try catalog([offline, first, second, plain])
        let form = try Form(catalog, host: nil, source: .menu())
        let picker = form.picker
        XCTAssertTrue(form.prompt.window.initialFirstResponder === picker)
        XCTAssertEqual(picker.numberOfItems, 5)
        XCTAssertFalse(try XCTUnwrap(picker.item(at: 0)).isEnabled)
        XCTAssertFalse(try XCTUnwrap(picker.item(at: 1)).isEnabled)
        let submit = try XCTUnwrap(form.prompt.buttons.first)
        XCTAssertFalse(submit.isEnabled)
        XCTAssertFalse(form.approval.isEnabled)
        XCTAssertThrowsError(try form.selection())
        func choose(_ tag: Int) {
            XCTAssertTrue(picker.selectItem(withTag: tag))
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        }
        choose(1)
        XCTAssertTrue(submit.isEnabled)
        XCTAssertTrue(form.approval.isEnabled)
        form.approval.performClick(nil)
        XCTAssertTrue(try form.selection().1)
        choose(2)
        XCTAssertEqual(form.approval.state, .off)
        XCTAssertEqual(try form.selection().0.name, "second")
        XCTAssertFalse(try form.selection().1)
        form.approval.performClick(nil)
        // An unacknowledged change in the control must also fail closed.
        XCTAssertTrue(picker.selectItem(withTag: 1))
        XCTAssertThrowsError(try form.selection())
        choose(3)
        XCTAssertFalse(form.approval.isEnabled)
        XCTAssertFalse(try form.selection().1)
        form.approval.state = .on
        XCTAssertThrowsError(try form.selection())
        choose(1)
        XCTAssertEqual(form.approval.state, .off)
        XCTAssertFalse(try form.selection().1)
        let shortcut = try Form(self.catalog([first]), host: nil, source: .shortcuts)
        XCTAssertEqual(try shortcut.selection().0.name, "first")
        XCTAssertNil(shortcut.approval.superview)
        shortcut.approval.state = .on
        XCTAssertThrowsError(try shortcut.selection())
        XCTAssertThrowsError(try Form(self.catalog([offline]), host: nil, source: .menu()))
        XCTAssertThrowsError(try Form(self.catalog([]), host: "build-box", source: .menu())) {
            XCTAssertTrue($0.localizedDescription.contains("build-box"))
        }
    }

    @MainActor func testPickerKeepsThirtyTwoSimilarNamesAndDisplaysTheSelectedTarget() throws {
        let prefix = String(repeating: "a", count: 62)
        let rows: [[String: Any]] = (0..<32).map { index in
            ["name": prefix + String(format: "%02d", index), "attached": false, "exited": false,
             "pane_count": 1, "workspace_id": String(format: "%064d", index)]
        }
        let host = String(repeating: "u", count: 64) + "@" + String(repeating: "h", count: 253)
        let form = try AkittyApplication.WorkspaceAttachmentForm(catalog(rows, remote: true), host: host, source: .menu())
        XCTAssertTrue(form.prompt.messageText.contains(host))
        XCTAssertNil(form.approval.superview)
        let picker = form.picker
        XCTAssertEqual(picker.numberOfItems, 33)
        for i in 0..<32 {
            XCTAssertTrue(picker.selectItem(withTag: i))
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            let entry = try form.selection().0
            XCTAssertEqual(entry.name, rows[i]["name"] as? String)
            XCTAssertEqual(picker.toolTip, entry.pickerTitle)
            XCTAssertEqual(picker.selectedItem?.toolTip, entry.pickerTitle)
        }
    }

    @MainActor func testOverviewPickerExplainsBusyAndExitedRowsWithoutOfferingTheWrongAction() throws {
        let busy: [String: Any] = ["name": "busy", "attached": true, "exited": false,
            "pane_count": 1, "workspace_id": String(repeating: "a", count: 64),
            "approval_instance": String(repeating: "b", count: 64)]
        let exited: [String: Any] = ["name": "done", "attached": false, "exited": true,
            "pane_count": 2, "workspace_id": String(repeating: "c", count: 64)]
        let catalog = try catalog([busy, exited])
        let form = try AkittyApplication.WorkspaceAttachmentForm(catalog, host: nil, source: .localOverview)
        XCTAssertThrowsError(try AkittyApplication.WorkspaceAttachmentForm(catalog, host: "lab", source: .localOverview))
        let button = try XCTUnwrap(form.prompt.buttons.first)
        XCTAssertNil(form.approval.superview)
        XCTAssertFalse(button.isEnabled)
        let picker = form.picker
        XCTAssertTrue(picker.accessibilityHelp()?.contains("Unavailable workspaces cannot be attached") == true)
        XCTAssertTrue(picker.selectItem(withTag: 0))
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertTrue(picker.titleOfSelectedItem?.contains("Attached elsewhere") == true)
        XCTAssertFalse(picker.titleOfSelectedItem?.contains("local approvals") == true)
        XCTAssertTrue(picker.accessibilityHelp()?.contains("Already attached") == true)
        XCTAssertFalse(button.isEnabled)
        XCTAssertThrowsError(try form.selection())
        XCTAssertTrue(picker.selectItem(withTag: 1))
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        XCTAssertTrue(picker.accessibilityHelp()?.contains("All shells exited") == true)
        XCTAssertEqual(button.title, "Attach")
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(try form.selection().0.name, "done")
        XCTAssertFalse(try form.selection().1)
    }

    @MainActor func testOverviewShowsTheFullWorkspaceNameAndActionForTheLongestEntry() throws {
        let name = String(repeating: "W", count: 64)
        let row: [String: Any] = ["name": name, "attached": true, "exited": true, "pane_count": 8,
            "workspace_id": String(repeating: "a", count: 64), "idle_seconds": UInt64.max]
        let form = try AkittyApplication.WorkspaceAttachmentForm(catalog([row]), host: nil, source: .localOverview)
        let stack = try XCTUnwrap(form.prompt.accessoryView as? NSStackView)
        let detail = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSTextField }.first)
        stack.layoutSubtreeIfNeeded()
        XCTAssertTrue(detail.stringValue.contains(name))
        XCTAssertTrue(detail.stringValue.contains("Already attached"))
        XCTAssertFalse(form.prompt.informativeText.contains("keeps its current setting"))
        let size = try XCTUnwrap(detail.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: detail.bounds.width, height: 500))
        XCTAssertLessThanOrEqual(size.height, detail.bounds.height)
    }

    @MainActor func testStalePickerCannotOpenAReplacementOrCreateAReviewWorkspace() async throws {
        let (app, helper, environment) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let client = WorkspaceClient(helper: helper, environment: environment)
        let window = try XCTUnwrap(app.windows.first)
        let old = try XCTUnwrap(window.active?.session)
        let target = try XCTUnwrap(window.workspace)
        let list = try await client.catalog(host: nil)
        let id = try XCTUnwrap(list.entries.first?.workspace_id)
        XCTAssertEqual(old.workspacePane?.attachment.workspaceID, id)
        _ = try await Task.detached { try old.endWorkspace() }.value
        window.window?.close()
        var preferences = TerminalPreferences()
        preferences.shell = "/bin/sh"
        let replacement = try await client.open(target, create: true, directory: nil, instance: nil,
                                                allowRequests: false, preferences: preferences)
        let current = try XCTUnwrap(replacement.sessions.first?.workspacePane?.attachment.workspaceID)
        XCTAssertNotEqual(current, id)
        replacement.discard()
        for _ in 0..<100 {
            if try await client.list(host: nil).first?.attached == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for (identity, review) in [(id, false), (nil, false), (current, true)] {
            do {
                let wrong = try await client.open(target, create: false, directory: nil, instance: nil, workspaceID: identity,
                                                  allowRequests: review, preferences: preferences)
                wrong.discard()
                XCTFail("Re-listing is required before a replacement can open")
            } catch AkittyError.core(let text) { XCTAssertTrue(text.contains("List workspaces again"), text) }
        }
        let restored = try await client.open(target, create: false, directory: nil, instance: nil, workspaceID: current,
                                             allowRequests: false, preferences: preferences)
        let live = try XCTUnwrap(restored.sessions.first)
        XCTAssertEqual(live.workspacePane?.attachment.workspaceID, current)
        XCTAssertFalse(live.acceptsLocalAgentRequests)
        _ = try await Task.detached { try live.endWorkspace() }.value
    }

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

    func testUpdateWorkerReleasesTransportObjectsBeforeTheNextWait() throws {
        weak var pending: NSObject?
        func reply(_ text: String) -> Data {
            // Model an autoreleased Foundation temporary inside the transport.
            let token = NSObject()
            pending = token
            _ = Unmanaged.passRetained(token).autorelease()
            return Data(text.utf8)
        }
        try autoreleasepool {
            for changed in [false, true, false] {
                let observed = try WorkspaceUpdates.waitForChange { reply(#"{"changed":\#(changed)}"#) }
                XCTAssertEqual(observed, changed)
                XCTAssertNil(pending)
            }
            for invalid in ["{}", "{", #"{"changed":1}"#] {
                XCTAssertThrowsError(try WorkspaceUpdates.waitForChange { reply(invalid) }) {
                    XCTAssertTrue($0 is DecodingError)
                }
                XCTAssertNil(pending)
            }
            XCTAssertThrowsError(try WorkspaceUpdates.waitForChange {
                _ = reply("")
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
            }) {
                XCTAssertEqual(($0 as NSError).domain, NSPOSIXErrorDomain)
                XCTAssertEqual(($0 as NSError).code, Int(EPIPE))
            }
            XCTAssertNil(pending)
            XCTAssertThrowsError(try WorkspaceUpdates.waitForChange {
                _ = reply("")
                throw CancellationError()
            }) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertNil(pending)
        }
    }

    func testTransportRecognizesRelayExitBeforeARequest() async throws {
        let connection = try WorkspaceConnection(host: nil, helper: URL(fileURLWithPath: "/usr/bin/false"))
        for _ in 0..<100 where connection.isConnected {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(connection.isConnected)
    }

    func editConnection(reply: String, log: URL? = nil, truncate: Bool = false,
                        rejectFirstSizeUntil: URL? = nil) throws -> WorkspaceConnection {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent("layout-reply-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: helper) }
        let script = #"""
        #!/usr/bin/env python3
        import json, os, sys
        stream = sys.stdin.buffer
        while header := stream.read(4):
            request = json.loads(stream.read(int.from_bytes(header, 'big')))
            data = b'{"version":1,"ok":true,"data":{}}'
            if "EDIT_LOG" in os.environ:
                size = request.get("layout", {}).get("window_size", {})
                with open(os.environ["EDIT_LOG"], "a") as log:
                    print(request["op"], size.get("width", request.get("placement", "-")), file=log)
            if request["op"] == "save_layout" and "REFUSE_SIZE_UNTIL" in os.environ:
                import time
                path = os.environ.pop("REFUSE_SIZE_UNTIL")
                for _ in range(300):
                    if os.path.exists(path):
                        break
                    time.sleep(0.01)
                data = b'{"version":1,"ok":false,"error":"Layout refused."}'
            if request["op"] in ("add_pane", "end_panes"):
                data = os.environ["REPLY"].encode()
                if os.environ.get("TRUNCATE") == "1":
                    sys.stdout.buffer.write(len(data).to_bytes(4, 'big') + data[:len(data)//2])
                    break
            sys.stdout.buffer.write(len(data).to_bytes(4, 'big') + data)
            sys.stdout.buffer.flush()
        """#
        try Data(script.utf8).write(to: helper, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        var env = ProcessInfo.processInfo.environment
        env["REPLY"] = reply; env["EDIT_LOG"] = log?.path; env["TRUNCATE"] = truncate ? "1" : nil
        env["REFUSE_SIZE_UNTIL"] = rejectFirstSizeUntil?.path
        return try WorkspaceConnection(host: nil, helper: helper, environment: env)
    }

    func testServingLimitRejectsOversizedLayoutsAndStopsEditsBeforeSaving() async throws {
        let target = WorkspaceTarget(host: nil, name: "small")
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let start = Data(#"{"layout":{"tabs":[{"panes":[1],"focused":1,"weights":[1]}],"selected":1}}"#.utf8)
        let two = Data(#"{"layout":{"tabs":[{"panes":[1,2],"focused":1,"weights":[1,1]}],"selected":1}}"#.utf8)
        let nine = Data(#"{"layout":{"tabs":[{"panes":[1,2,3,4,5,6,7,8,9],"focused":1,"weights":[1,1,1,1,1,1,1,1,1]}],"selected":1}}"#.utf8)
        for (limit, reply) in [(0, start), (1, two), (8, nine), (9, start)] {
            let stale = try editConnection(reply: "{}", log: log)
            defer { stale.disconnect() }
            XCTAssertThrowsError(try WorkspaceAttachment.open(target, data: stale, response: reply, paneLimit: limit))
            XCTAssertFalse(stale.isConnected)
        }
        let connection = try editConnection(reply: "{}", log: log)
        defer { connection.disconnect() }
        let opening = try WorkspaceAttachment.open(target, data: connection, response: start, paneLimit: 1)
        defer { opening.discard() }
        let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
        let layout = try XCTUnwrap(opening.layout)
        let expanded = try XCTUnwrap(layout.addingPane(2, relativeTo: 1, placement: .split))
        XCTAssertThrowsError(try writer.save(expanded))
        XCTAssertThrowsError(try writer.add(relativeTo: 1, placement: .tab, layout: layout)) {
            XCTAssertEqual($0.localizedDescription, "This workspace has reached its limit of 1 pane.")
        }
        XCTAssertTrue(connection.isConnected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
    }

    func testPaneCreationKeepsWriterOnlyAfterAValidRefusalOrMatchingLayout() async throws {
        let initial = Data(#"{"layout":{"tabs":[{"panes":[1],"focused":1,"weights":[1]}],"selected":1}}"#.utf8)
        let valid = #"{"version":1,"ok":true,"data":{"pane":2,"layout":{"tabs":[{"panes":[1,2],"focused":2,"weights":[1,1]}],"selected":2}}}"#
        let refusal = #"{"version":1,"ok":false,"error":"Workspace limit reached."}"#
        for reply in [valid, refusal, "{", "{}", #"{"version":1,"ok":true}"#, #"{"version":1,"ok":true,"data":0}"#,
                      #"{"version":1,"ok":false}"#, valid.replacingOccurrences(of: "[1,2]", with: "[2,1]")] {
            let connection = try editConnection(reply: reply)
            defer { connection.disconnect() }
            let opening = try WorkspaceAttachment.open(.init(host: nil, name: "layout"), data: connection, response: initial)
            let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
            let layout = try XCTUnwrap(opening.layout)
            do {
                let addition = try await Task.detached { try writer.add(relativeTo: 1, placement: .split, layout: layout) }.value
                XCTAssertEqual(reply, valid)
                XCTAssertEqual(addition.session.workspacePane?.id, 2)
                XCTAssertEqual(addition.layout.tabs.first?.weights, [1, 1])
            } catch {
                XCTAssertNotEqual(reply, valid)
                if reply == refusal { XCTAssertEqual(error.localizedDescription, "Workspace limit reached.") }
            }
            XCTAssertEqual(connection.isConnected, reply == valid || reply == refusal, reply)
            opening.discard()
        }
        XCTAssertThrowsError(try CoreBridge.payload(Data(#"{"version":1,"ok":true,"data":0}"#.utf8)))
    }

    func testStackedEditsRequireNegotiationAndNeverRetryAmbiguousResults() async throws {
        let identity = String(repeating: "a", count: 64)
        let start = #"{"workspace_id":"\#(identity)","layout":{"tabs":[{"panes":[1],"focused":1,"weights":[1]}],"selected":1}}"#
        let three = #"{"workspace_id":"\#(identity)","layout":{"tabs":[{"panes":[1,2,3],"focused":3,"weights":[1],"row_weights":[[1,1,1]]}],"selected":3}}"#
        let valid = #"{"version":1,"ok":true,"data":{"pane":2,"layout":{"tabs":[{"panes":[1,2],"focused":2,"weights":[1],"row_weights":[[1,1]]}],"selected":2}}}"#
        let flat = valid.replacingOccurrences(of: #""weights":[1],"row_weights":[[1,1]]"#, with: #""weights":[1,1]"#)
        let refusal = #"{"version":1,"ok":false,"error":"Pane limit reached."}"#
        let replies = [
            "unsupported": valid, "success": valid, "truncated": valid, "malformed": "{", "flattened": flat,
            "refused": refusal, "empty": refusal.replacingOccurrences(of: "Pane limit reached.", with: ""),
            "mismatch": valid.replacingOccurrences(of: #""pane":2"#, with: #""workspace_id":"other","pane":2"#),
            "end": flat.replacingOccurrences(of: #""pane":2,"#, with: "")
        ]
        for (scenario, reply) in replies {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("edits-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: log) }
            let connection = try editConnection(reply: reply, log: log, truncate: scenario == "truncated")
            defer { connection.disconnect() }
            let opening = try WorkspaceAttachment.open(.init(host: nil, name: "stack"), data: connection,
                response: Data((scenario == "end" ? three : start).utf8), workspaceID: identity, supportsStacks: scenario != "unsupported")
            defer { opening.discard() }
            let layout = try XCTUnwrap(opening.layout)
            let session = try XCTUnwrap(opening.sessions.last)
            let writer = try XCTUnwrap(session.workspacePane?.attachment)
            do {
                if scenario == "end" {
                    _ = try await Task.detached { try writer.end([session], layout: layout) }.value
                    XCTFail("An end reply flattened a column with two surviving panes.")
                } else {
                    let addition = try await Task.detached { try writer.add(relativeTo: 1, placement: .below, layout: layout) }.value
                    XCTAssertEqual(scenario, "success")
                    XCTAssertEqual(addition.layout, layout.addingPane(2, relativeTo: 1, placement: .below))
                }
            } catch {
                XCTAssertNotEqual(scenario, "success", error.localizedDescription)
                if scenario == "refused" { XCTAssertEqual(error.localizedDescription, "Pane limit reached.") }
            }
            XCTAssertEqual(connection.isConnected, ["success", "unsupported", "refused"].contains(scenario), scenario)
            if scenario == "unsupported" { XCTAssertFalse(FileManager.default.fileExists(atPath: log.path)) }
            else {
                let edit = scenario == "end" ? "end_panes -" : "add_pane below"
                XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "save_layout -\n\(edit)\n", scenario)
            }
        }
    }

    func testTransportRecognizesClosedRelayStreamWhileProcessIsStillAlive() async throws {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent("stream-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: helper) }
        let script = "#!/bin/sh\nexec /bin/sleep 15 </dev/null >/dev/null\n"
        try Data(script.utf8).write(to: helper, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let connection = try WorkspaceConnection(host: nil, helper: helper)
        defer { connection.disconnect() }
        for _ in 0..<100 where connection.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(connection.isConnected, "A relay with both ends closed cannot carry a request.")
    }

    @MainActor func privateWorkspaceHelper(daemon: Process = Process()) async throws -> (URL, [String: String]) {
        try await Self.privateWorkspaceHelper(for: self, daemon: daemon)
    }

    @MainActor static func privateWorkspaceHelper(for test: XCTestCase, daemon: Process = Process()) async throws -> (URL, [String: String]) {
        _ = NSApplication.shared
        let binPath = ProcessInfo.processInfo.environment["AKITTY_RUST_LIB_DIR"]
            ?? URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("target/debug").path
        let helper = URL(fileURLWithPath: binPath).appendingPathComponent("akitty-workspace")
        let directory = "/tmp/ak-swift-" + UUID().uuidString
        var environment = ProcessInfo.processInfo.environment
        environment["AKITTY_WORKSPACE_DIR"] = directory
        environment["SHELL"] = "/bin/sh"
        environment["HOME"] = directory
        environment["ZDOTDIR"] = directory
        // These private interactive shells receive literal Unicode keystrokes
        // and pastes. In the C locale /bin/sh treats UTF-8 bytes as editing keys.
        environment["LC_ALL"] = "en_US.UTF-8"
        environment.removeValue(forKey: "ENV")
        environment.removeValue(forKey: "BASH_ENV")
        environment.removeValue(forKey: "INPUTRC")
        let testEnv = environment
        daemon.executableURL = helper
        daemon.arguments = ["serve"]
        daemon.environment = testEnv
        try daemon.run()
        test.addTeardownBlock {
            if daemon.isRunning { daemon.terminate(); daemon.waitUntilExit() }
            try? FileManager.default.removeItem(atPath: directory)
        }
        let socket = directory + "/session.sock"
        for _ in 0..<200 where daemon.isRunning && !FileManager.default.fileExists(atPath: socket) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard daemon.isRunning, FileManager.default.fileExists(atPath: socket) else {
            throw AkittyError.core("The private workspace helper did not start listening.")
        }
        return (helper, testEnv)
    }

    @MainActor func newWorkspace(reserveUpdateOffer: Bool = false, layouts: Bool = false,
                                        displayHost: String? = nil) async throws -> (AkittyApplication, URL, [String: String]) {
        let (helper, testEnv) = try await privateWorkspaceHelper()
        let app = AkittyApplication()
        let target = WorkspaceTarget(host: displayHost, name: "native")
        let first = try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: testEnv)
            try connection.hello()
            if layouts {
                let response = try connection.payload(["op": "create_layout", "name": target.name, "shell": "/bin/sh"])
                return try WorkspaceAttachment.open(target, data: connection, response: response)
            }
            _ = try connection.payload(["op": "create", "name": target.name, "shell": "/bin/sh"])
            if reserveUpdateOffer { _ = try connection.payload(["op": "prepare_updates"]) }
            return WorkspaceOpening(single: TerminalSession(workspace: target, connection: connection))
        }.value
        try app.showWorkspaceTerminal(first)
        return (app, helper, testEnv)
    }

    @MainActor func testLostWriterRetiresUpdatesAndLeavesOnlyTheLastScreen() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.first)
        let view = try XCTUnwrap(window.active)
        let target = try XCTUnwrap(window.workspace)
        try await waitForLayout(window, count: 1)
        for _ in 0..<150 where !view.hasWorkspaceUpdateSource { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(view.hasWorkspaceUpdateSource)
        view.send("printf '\\np=%d!\\n' \"$$\"\r")
        let snapshot = try await waitForScreen(view) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(snapshot))
        window.perform(.newTab)
        try await waitForLayout(window, count: 2)
        let foreground = try XCTUnwrap(window.active)
        XCTAssertFalse(foreground === view)
        _ = try await waitForScreen(foreground) { _ in true }
        view.agentAttention.report("waiting", visible: false)
        view.setAgentActivity(.init(agent: "codex", sessionID: "old", state: .waiting),
                              receipt: .init(agent: "codex", sessionID: "old", event: "waiting", received: .now))
        XCTAssertNotNil(view.lastAgentReport)
        let attachment = try XCTUnwrap(view.session.workspacePane?.attachment)
        XCTAssertTrue(window.canMoveWorkspacePane(.left))
        attachment.disconnect()
        XCTAssertFalse(window.moveWorkspacePane(.left))
        XCTAssertEqual(window.workspaceLayout()?.tabs.map(\.panes), [[1], [2]])
        // Only the active tab polls. A hidden tab must not keep stale badges
        // until its next safety timer.
        foreground.poll()
        for _ in 0..<50 where !view.workspaceDisconnectReported { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(foreground.workspaceDisplayState, .disconnected)
        XCTAssertEqual(view.workspaceDisplayState, .disconnected)
        XCTAssertEqual(foreground.accessibilityLabel(), "Pane 2, local workspace native, Disconnected · Last screen")
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace native, Disconnected · Last screen")
        XCTAssertTrue(view.accessibilityHelp()?.contains("read only") == true)
        let bar = try XCTUnwrap(window.workspaceBar)
        XCTAssertEqual(bar.status.stringValue, "Disconnected · Last screen")
        XCTAssertEqual(bar.detach.title, "Close")
        XCTAssertTrue(bar.end.isHidden)
        XCTAssertFalse(bar.end.isEnabled)
        XCTAssertFalse(bar.attach.isHidden)
        XCTAssertEqual(bar.attach.title, "Reattach…")
        XCTAssertTrue(bar.lastScreen.isEnabled)
        XCTAssertFalse(bar.lastScreen.isHidden)
        window.confirmWorkspaceEnd()
        XCTAssertNil(window.window?.attachedSheet)
        XCTAssertFalse(foreground.hasWorkspaceUpdateSource)
        XCTAssertNil(view.agentActivity)
        XCTAssertNil(view.lastAgentReport)
        XCTAssertNil(view.agentAttention.kind)
        XCTAssertFalse(view.hasWorkspaceUpdateSource)
        XCTAssertFalse(view.pollsAtDisplayRate)
        XCTAssertEqual(Self.pid(try XCTUnwrap(view.snapshot)), pid)
        XCTAssertEqual(window.panes.first?.status.stringValue, "Disconnected · Last screen")
        view.send("printf '\\n%s%s\\n' SHOULD_NOT _REPLAY\r")
        view.applySnapshot(.success(snapshot))
        view.setAgentActivity(.init(agent: "codex", sessionID: "late", state: .waiting),
                              receipt: .init(agent: "codex", sessionID: "late", event: "waiting", received: .now))
        XCTAssertNil(view.lastAgentReport)
        // A turn end clears the activity but still carries a receipt.
        view.setAgentActivity(nil, receipt: .init(agent: "codex", sessionID: "late", event: "done", received: .now))
        XCTAssertNil(view.lastAgentReport)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(view.agentActivity)
        XCTAssertNil(view.lastAgentReport)
        XCTAssertFalse(view.pollsAtDisplayRate)
        XCTAssertFalse(view.hasWorkspaceUpdateSource)
        XCTAssertEqual(window.panes.first?.status.stringValue, "Disconnected · Last screen")
        window.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let replacement = try XCTUnwrap(restored.panes.first?.terminal)
        let after = try await waitForScreen(replacement) { Self.pid($0) == pid }
        XCTAssertFalse(after.lines.contains { $0.contains("SHOULD_NOT_REPLAY") })
        XCTAssertNil(replacement.lastAgentReport)
        let session = replacement.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspaceBarAtNarrowWidthsKeepsHostKindAndActionsVisible() throws {
        _ = NSApplication.shared
        let app = AkittyApplication()
        let window = try TerminalWindow(app: app, headless: true, createInitialTab: false)
        let host = try XCTUnwrap(window.window)
        defer { host.close() }
        let strip = WorkspaceBar(owner: window)
        let container = NSView()
        host.contentView = container
        strip.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        host.makeKeyAndOrderFront(nil)
        for (i, state) in [WorkspaceDisplayState.notifications, .polling, .stale, .exited, .disconnected, .connecting].enumerated() {
            let wide = i == 0 || i == 5
            host.setContentSize(NSSize(width: wide ? 960 : 400, height: 300))
            strip.update(target: .init(host: "user@build-server.shared.example", name: "application"),
                         pane: 4, count: 5, state: state, exit: 7, waiting: i < 3 ? 12 : 0, editing: false, hasScreen: true)
            host.layoutIfNeeded()
            XCTAssertEqual(strip.lastScreen.isHidden, state != .disconnected)
            let buttons = state == .disconnected ? [strip.lastScreen, strip.detach, strip.attach] : [strip.detach, strip.end]
            for control in buttons {
                XCTAssertTrue(control.isEnabled)
                XCTAssertNotNil(control.superview)
                XCTAssertTrue(strip.bounds.contains(strip.convert(control.bounds, from: control)))
                XCTAssertNotNil(control.accessibilityLabel())
            }
            XCTAssertEqual(strip.location.stringValue, "SSH")
            XCTAssertEqual(strip.location.accessibilityIdentifier(), "workspace-connection-kind")
            XCTAssertEqual(strip.identity.accessibilityIdentifier(), "workspace-location")
            XCTAssertGreaterThan(strip.location.bounds.width, 10)
            XCTAssertGreaterThan(strip.identity.bounds.width, 300)
            XCTAssertEqual(strip.frame.height, wide ? 32 : 52)
            XCTAssertGreaterThan(strip.status.bounds.width, 10)
            XCTAssertEqual(strip.pending.isHidden, i >= 3)
            if i < 3 { XCTAssertTrue(strip.pending.accessibilityLabel()?.contains("12 pending requests") == true) }
            if state == .exited { XCTAssertEqual(strip.status.stringValue, "Exited (7)") }
        }
    }

    @MainActor func testWorkspaceBarTargetsItsOwnWindowAndEndDefaultsToCancel() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        let first = try XCTUnwrap(owner.active)
        first.send("printf '\\np=%d!\\n' \"$$\"\r")
        let before = try await waitForScreen(first) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(before))
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertEqual(bar.location.stringValue, "Local")
        XCTAssertEqual(bar.identity.stringValue, "native · Pane 1 · 1/8")
        owner.perform(.split)
        XCTAssertFalse(bar.end.isEnabled)
        try await waitForLayout(owner, count: 2)
        XCTAssertEqual(bar.identity.stringValue, "native · Pane 2 · 2/8")
        XCTAssertTrue(bar.end.isEnabled)
        owner.focus(first)
        XCTAssertEqual(bar.identity.stringValue, "native · Pane 1 · 2/8")
        let ordinary = try app.createTerminalWindow(headless: true)
        XCTAssertNil(ordinary.workspaceBar)
        XCTAssertNil(ordinary.labelTarget)
        XCTAssertNil(WorkspaceDiagnostics(window: ordinary))
        let overview = AgentOverviewController(source: { app.windows }, pending: { id in
            id == first.session.id || id == ordinary.active?.session.id ? .init(count: 1, oldestWait: 2) : nil
        }) { _, _ in }
        defer { overview.close() }
        overview.search.stringValue = "unrelated"
        overview.filterPending(in: owner)
        XCTAssertEqual(overview.entries.map(\.row.sessionID), [first.session.id])
        XCTAssertTrue(overview.search.stringValue.isEmpty)
        XCTAssertEqual(overview.window?.title, "Agent Overview — native")
        let host = try XCTUnwrap(owner.window)
        bar.end.performClick(nil)
        let cancel = try XCTUnwrap(host.attachedSheet)
        XCTAssertNil(ordinary.window?.attachedSheet)
        XCTAssertEqual(cancel.defaultButtonCell?.title, "Cancel")
        owner.detachWorkspace()
        XCTAssertTrue(host.isVisible)
        host.endSheet(cancel, returnCode: .alertSecondButtonReturn)
        for _ in 0..<100 where host.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(first.session.workspaceDisconnected)
        bar.detach.performClick(nil)
        XCTAssertTrue(first.session.workspaceDisconnected)
        XCTAssertTrue(app.windows.first === ordinary)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        overview.refresh()
        XCTAssertTrue(overview.entries.isEmpty, "the detached window's scope cannot follow another approval")
        let screen = try await waitForScreen(restored.panes[0].terminal) { Self.pid($0) == pid }
        XCTAssertEqual(Self.pid(screen), pid)
        let restoredHost = try XCTUnwrap(restored.window)
        let sessions = restored.panes.map(\.terminal.session)
        for session in sessions { try app.workspacePaneLabels.set("Tests", for: XCTUnwrap(WorkspacePaneLabels.Key(session))) }
        try XCTUnwrap(restored.workspaceBar).end.performClick(nil)
        let confirm = try XCTUnwrap(restoredHost.attachedSheet)
        XCTAssertEqual(confirm.defaultButtonCell?.title, "Cancel")
        ordinary.window?.makeKeyAndOrderFront(nil)
        restoredHost.endSheet(confirm, returnCode: .alertFirstButtonReturn)
        for _ in 0..<300 where app.windows.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(app.windows.first === ordinary)
        XCTAssertFalse(try XCTUnwrap(ordinary.active).isShutdown)
        XCTAssertTrue(sessions.allSatisfy { app.workspacePaneLabels.label(for: $0) == nil })
        let remaining = try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
            defer { connection.disconnect() }
            return try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"]))
        }.value
        XCTAssertTrue(remaining.isEmpty)
    }

    func checkExport(_ data: Data, active: Int, matches: Bool) async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/check-workspace-diagnostics.py")
        let report = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: report, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: report) }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        check.arguments = ["-IB", script.path, report.path, "--expect-active", String(active)]
        check.standardInput = FileHandle.nullDevice; check.standardOutput = FileHandle.nullDevice
        try check.run()
        defer { if check.isRunning { check.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while check.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard !check.isRunning else { return XCTFail("The offline report check timed out") }
        XCTAssertEqual(check.terminationReason, .exit)
        XCTAssertEqual(check.terminationStatus, matches ? 0 : 1)
    }

    @MainActor func testDiagnosticsContainOnlyAnonymousAggregateStateEvenWithUntrustedOutput() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true, displayHost: "private.example")
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        try await waitForLayout(owner, count: 1)
        let first = try XCTUnwrap(owner.active)
        first.send("printf '\\033]2;PRIVATE_TITLE\\007\\n%s%s\\n' PRIVATE _OUTPUT\r")
        _ = try await waitForScreen(first) { $0.lines.contains { $0.hasPrefix("PRIVATE_OUTPUT") } }
        owner.perform(.newTab)
        try await waitForLayout(owner, count: 2)
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertEqual(bar.location.stringValue, "SSH")
        XCTAssertTrue(bar.identity.stringValue.contains("private.example"))
        let current = try XCTUnwrap(owner.active)
        current.applySnapshot(.failure(AkittyError.core("PRIVATE_ERROR")))
        XCTAssertEqual(bar.status.stringValue, "Stale screen · Input may lag")
        let report = try XCTUnwrap(WorkspaceDiagnostics(window: owner))
        let data = try report.encoded()
        XCTAssertLessThan(data.count, 1024)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for value in ["PRIVATE", "private.example", "native", "printf", "sessionID", "command", "path"] {
            XCTAssertFalse(text.contains(value))
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["schema", "transport", "tabs", "panes", "paneLimit", "displayStates", "softwareFallbacks", "totals"])
        XCTAssertEqual(body["transport"] as? String, "ssh")
        XCTAssertEqual(body["tabs"] as? Int, 2)
        XCTAssertEqual(body["panes"] as? Int, 2)
        XCTAssertEqual(body["paneLimit"] as? Int, 8)
        XCTAssertEqual(report.displayStates["stale"], 1)
        XCTAssertEqual(report.displayStates.values.reduce(0, +), 2)
        XCTAssertEqual(report.totals.snapshotFailures, 1)
        XCTAssertGreaterThan(report.totals.snapshotReplies, 0)
        XCTAssertEqual(report.totals.snapshotReplies, current.workspaceCounters.snapshotReplies + first.workspaceCounters.snapshotReplies)
        let totals = try XCTUnwrap(body["totals"] as? [String: Any])
        XCTAssertEqual(Set(totals.keys), ["notifications", "fallbackTransitions", "timerTicks", "snapshotReplies", "snapshotFailures", "queueRejections"])
        try await checkExport(data, active: 2, matches: false)
    }

    @MainActor func testStaleWorkspaceSnapshotClearsAfterAConfirmedRefreshAndWakePollsAgain() async throws {
        let (app, _, _) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        XCTAssertNil(window.labelTarget, "A legacy pane has no stable workspace identity")
        defer { window.window?.close() }
        let view = try XCTUnwrap(window.active)
        let screen = try await waitForScreen(view) { _ in true }
        let original = try XCTUnwrap(app.workspaceEntities().first)
        var states: [PaneStatus] = []
        let deliver = view.onPaneStatus
        view.onPaneStatus = { states.append($0); deliver?($0) }
        view.agentAttention.report("waiting", visible: false)
        let overview = AgentOverviewController(source: { [window] }) { _, _ in }
        defer { overview.close() }
        view.applySnapshot(.failure(AkittyError.core("Unexpected snapshot data")))
        XCTAssertEqual(view.workspaceDisplayState, .stale)
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace native, Stale screen")
        XCTAssertEqual(view.accessibilityHelp(), WorkspaceDisplayState.delayedInput)
        XCTAssertEqual(view.snapshot?.revision, screen.revision)
        XCTAssertEqual(view.workspaceCounters.snapshotFailures, 1)
        let stale = try XCTUnwrap(app.workspaceEntities().first)
        XCTAssertEqual(stale.id, original.id)
        XCTAssertEqual(stale.state, "Stale screen")
        XCTAssertEqual(states.last?.display, "Stale screen")
        XCTAssertEqual(states.last?.kind, .problem)
        overview.refresh()
        let row = try XCTUnwrap(overview.entries.first?.row)
        XCTAssertEqual(row.state, stale.state)
        XCTAssertEqual(row.controller, "Unknown")
        XCTAssertNil(row.attention)
        XCTAssertFalse(row.unread)
        XCTAssertNil(row.shellDirectory)
        view.applySnapshot(.success(nil))
        XCTAssertEqual(view.accessibilityLabel(), "Pane 1, local workspace native")
        XCTAssertNotEqual(view.accessibilityHelp(), WorkspaceDisplayState.delayedInput)
        XCTAssertEqual(app.workspaceEntities().first?.state, original.state)
        XCTAssertNotEqual(states.last?.display, "Stale screen")
        XCTAssertNotEqual(states.last?.kind, .failure)
        overview.refresh()
        XCTAssertEqual(overview.entries.first?.row.attention, .waiting)
        XCTAssertEqual(view.workspaceDisplayState, view.hasWorkspaceUpdateSource ? .notifications : .polling)
        let replies = view.workspaceCounters.snapshotReplies
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        for _ in 0..<100 where view.workspaceCounters.snapshotReplies == replies { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(view.workspaceCounters.snapshotReplies, replies)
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

    @MainActor func testHiddenWorkspaceAppliesBackpressureToHintsAndStillReceivesTheLastLine() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        let window = try XCTUnwrap(app.windows.first)
        defer { window.window?.close() }
        let view = try XCTUnwrap(window.active)
        for _ in 0..<200 where !view.hasWorkspaceUpdateSource || view.snapshot == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.hasWorkspaceUpdateSource)
        XCTAssertTrue(view.hasDirectWorkspaceUpdates, "The same local helper should not need a relay per watcher.")
        view.isHidden = true
        let before = view.workspaceCounters
        view.send("i=0; while [ $i -lt 50 ]; do echo $i; i=$((i+1)); sleep 0.02; done; printf '\\n%s%s\\n' BURST _FINISHED\r")
        // No explicit polling. The final output must arrive via the deferred refresh.
        for _ in 0..<500 where view.snapshot?.lines.contains(where: { $0.hasPrefix("BURST_FINISHED") }) != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.snapshot?.lines.contains(where: { $0.hasPrefix("BURST_FINISHED") }) == true)
        let hints = view.workspaceCounters.notifications - before.notifications
        let replies = view.workspaceCounters.snapshotReplies - before.snapshotReplies
        XCTAssertGreaterThan(hints, 0)
        XCTAssertLessThanOrEqual(hints, replies + 2, "one outstanding hint and one snapshot may overlap")
        XCTAssertEqual(view.workspaceCounters.fallbackTransitions, before.fallbackTransitions)
        view.isHidden = false
        view.send("printf '\\n%s%s\\n' FOCUS _RESTORED\r")
        for _ in 0..<200 where view.snapshot?.lines.contains(where: { $0.hasPrefix("FOCUS_RESTORED") }) != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.snapshot?.lines.contains(where: { $0.hasPrefix("FOCUS_RESTORED") }) == true)
    }

    @MainActor func testRevealingALocalWorkspacePollsImmediatelyWhileAHiddenRefreshIsPending() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        let owner = try XCTUnwrap(app.windows.first)
        defer { owner.window?.close() }
        let view = try XCTUnwrap(owner.active)
        view.isHidden = true
        for _ in 0..<300 where !view.hasDirectWorkspaceUpdates || view.snapshot == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.hasDirectWorkspaceUpdates)
        try await Task.sleep(for: .milliseconds(650))
        var starts = 0
        view.onNativeFrameEvent = { if case .snapshotStarted = $0 { starts += 1 } }
        defer { view.onNativeFrameEvent = nil }
        let replies = view.workspaceCounters.snapshotReplies
        view.requestAutomaticRefresh()
        for _ in 0..<200 where view.workspaceCounters.snapshotReplies == replies {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThan(view.workspaceCounters.snapshotReplies, replies)
        let before = starts
        view.requestAutomaticRefresh()
        XCTAssertEqual(starts, before, "An immediate second hidden refresh must be coalesced.")
        view.isHidden = false
        XCTAssertEqual(starts, before + 1, "Reveal must start a snapshot without waiting for the hidden deadline.")
    }

    @MainActor func testDiscardedViewReleasesItsDirectWatcherWhileTheWriterStaysOpen() async throws {
        let (app, helper, env) = try await newWorkspace()
        defer { app.windows.forEach { $0.window?.close() } }
        let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
        defer { connection.disconnect() }
        _ = try await Task.detached {
            try connection.payload(["op": "create", "name": "discard", "shell": "/bin/sh"])
        }.value
        let session = TerminalSession(workspace: WorkspaceTarget(host: nil, name: "discard"), connection: connection)
        var view: TerminalView? = try TerminalView(forceSoftware: true, workspaceSession: session)
        let released = { [weak view] in view == nil }
        for _ in 0..<200 where view?.hasDirectWorkspaceUpdates != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view?.hasDirectWorkspaceUpdates == true)
        // Discard an unmounted view without shutting down the session.
        // Only one subscriber or outstanding offer is allowed per PTY.
        view = nil
        var available = false
        for _ in 0..<200 {
            if released(), (try? await Task.detached {
                try connection.payload(["op": "prepare_updates"])
            }.value) != nil { available = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(released())
        XCTAssertTrue(available)
        XCTAssertFalse(session.workspaceDisconnected)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testDifferentLocalRelayBuildKeepsNotificationsWithoutOpeningADirectChannel() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let directory = try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"])
        // Forward the original v1 traffic from a file that does not match
        // the daemon executable. This is still a terminal-only connection.
        let relay = URL(fileURLWithPath: directory).appendingPathComponent("terminal-relay")
        try "#!/bin/sh\nexec \"$FIXTURE_RELAY\" \"$@\"\n".write(to: relay, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: relay.path)
        var variables = env
        variables["FIXTURE_RELAY"] = helper.path
        let client = WorkspaceClient(helper: relay, environment: variables)
        let opening = try await client.open(.init(host: nil, name: "older"), create: true, directory: nil,
                                            instance: nil, allowRequests: false, preferences: .init())
        let owner = try app.showWorkspaceTerminal(opening)
        let view = try XCTUnwrap(owner.active)
        for _ in 0..<300 where !view.hasWorkspaceUpdateSource || view.snapshot == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.hasWorkspaceUpdateSource)
        XCTAssertFalse(view.hasDirectWorkspaceUpdates)
        XCTAssertFalse(view.session.acceptsLocalAgentRequests)
        view.send("printf '\\n%s%s\\n' RELAY _WORKS\r")
        for _ in 0..<300 where view.snapshot?.lines.contains(where: { $0.hasPrefix("RELAY_WORKS") }) != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(view.snapshot?.lines.contains(where: { $0.hasPrefix("RELAY_WORKS") }) == true)
        XCTAssertEqual(view.workspaceDisplayState, .notifications)
        let session = view.session
        _ = try await Task.detached { try session.endWorkspace() }.value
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
                XCTAssertEqual(pane.workspaceDisplayState, .polling)
                XCTAssertEqual(window.workspaceBar?.status.stringValue, "Polling")
                XCTAssertTrue(window.workspaceBar?.identity.stringValue.hasSuffix("1/1") == true)
                XCTAssertGreaterThan(pane.workspaceCounters.timerTicks, 0)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Workspace polling did not pick up delayed output")
    }

    @MainActor func testOccludedWindowClosesWithoutAnimationAndReopensTheOriginalShell() async throws {
        let (helper, env) = try await privateWorkspaceHelper()
        let client = WorkspaceClient(helper: helper, environment: env)
        let app = AkittyApplication(workspaceClient: client)
        defer { app.windows.forEach { $0.window?.close() } }
        let target = WorkspaceTarget(host: nil, name: "occluded")
        let opening = try await client.open(target, create: true, directory: nil, instance: nil,
                                            allowRequests: false, preferences: .init(), starter: .three)
        let original = try app.mountWorkspace(opening)
        try await waitForLayout(original, count: 3)
        let window = try XCTUnwrap(original.window)
        let pane = try XCTUnwrap(original.active)
        let identity = try XCTUnwrap(pane.session.workspacePane?.attachment.workspaceID)
        pane.send("printf '\\np=%d!\\n' \"$$\"\r")
        let before = try await waitForScreen(pane) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(before))
        XCTAssertFalse(window.occlusionState.contains(.visible))
        XCTAssertEqual(window.animationBehavior, .default)
        window.close()
        XCTAssertEqual(window.animationBehavior, .none)
        XCTAssertTrue(app.windows.isEmpty)

        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let shown = try XCTUnwrap(restored.window)
        let active = try XCTUnwrap(restored.active)
        XCTAssertEqual(shown.animationBehavior, .default)
        XCTAssertTrue(shown.firstResponder === active)
        XCTAssertEqual(active.session.workspacePane?.attachment.workspaceID, identity)
        _ = try await waitForScreen(active) { Self.pid($0) == pid }
        let session = active.session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
    }

    @MainActor func testWindowCloseDetachesAndNativePaneReattaches() async throws {
        let (app, helper, testEnv) = try await newWorkspace()
        let window = try XCTUnwrap(app.windows.last)
        defer { window.window?.close() }
        let pane = try XCTUnwrap(window.active)
        _ = try await waitForScreen(pane) { _ in true }
        pane.send("printf 'p=%d!\\n' \"$$\"\r")
        let initial = try await waitForScreen(pane) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(initial))
        let first = pane.session
        let target = try XCTUnwrap(first.workspace)
        XCTAssertEqual(pane.appEntityIdentifier, EntityIdentifier(for: try XCTUnwrap(app.workspaceEntities().first)))
        XCTAssertNil(app.intentWindow(), "a named workspace cannot receive a local Siri or Agent action")
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
            modifierFlags: .option, timestamp: 0, windowNumber: try XCTUnwrap(window.window).windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertNil(pane.menu(for: click)?.item(withTitle: "Copy Siri Phrase"))
        pane.selectCells(from: (0, 0), to: (0, 5))
        for _ in 0..<100 where pane.accessibilitySelectedText()?.isEmpty != false {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pane.menu(for: click)?.items.map(\.title), ["Copy Selection"])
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
        XCTAssertEqual(pane.workspaceCounters.queueRejections, 1)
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

    @MainActor func waitForLayout(_ window: TerminalWindow, count: Int,
                                  file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if !window.workspaceEditing && window.panes.count == count {
                window.window?.layoutIfNeeded()
                if window.panes.allSatisfy({ $0.terminal.snapshot != nil }) { return }
                window.panes.forEach { $0.terminal.poll() }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ready = window.panes.filter { $0.terminal.snapshot != nil }.count
        let failure = "Expected \(count) live panes, found \(window.panes.count) with \(ready) snapshots (editing \(window.workspaceEditing))."
        XCTFail(failure, file: file, line: line)
        throw AkittyError.core(failure)
    }

    private func reopen(helper: URL, env: [String: String], target: WorkspaceTarget) async throws -> WorkspaceOpening {
        try await Task.detached {
            let connection = try WorkspaceConnection(host: nil, helper: helper, environment: env)
            for _ in 0..<200 {
                let entries = try JSONDecoder().decode([WorkspaceListing].self, from: connection.payload(["op": "list"]))
                if entries.first?.attached == false { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let payload = try connection.payload(["op": "attach_layout", "name": target.name])
            return try WorkspaceAttachment.open(target, data: connection, response: payload)
        }.value
    }

    @MainActor func reattach(_ app: AkittyApplication, helper: URL, env: [String: String],
                                     target: WorkspaceTarget) async throws -> TerminalWindow {
        let opening = try await reopen(helper: helper, env: env, target: target)
        try app.showWorkspaceTerminal(opening)
        let window = try XCTUnwrap(app.windows.last)
        try await waitForLayout(window, count: opening.sessions.count)
        return window
    }

    func testWorkspacePaneLabelsBoundInputAndSeparateHostsAtCapacity() throws {
        let id = String(repeating: "f", count: 64)
        func key(_ number: Int, host: String? = nil) -> WorkspacePaneLabels.Key {
            .init(host: host, name: "build", workspaceID: id, pane: UInt32(number))
        }
        var labels = WorkspacePaneLabels()
        for invalid in ["first\nsecond", "one\tline", "\u{202e}text", "[tests]", "host · secret",
                        String(repeating: "x", count: 25), "e" + String(repeating: "\u{301}", count: 48)] {
            XCTAssertThrowsError(try labels.set(invalid, for: key(1)))
        }
        for index in 1...WorkspacePaneLabels.limit {
            try labels.set("Tests", for: key(index))
        }
        XCTAssertThrowsError(try labels.set("Build", for: key(1, host: "remote")))
        try labels.set(String(repeating: "🧪", count: 24), for: key(1))
        try labels.set("  " + String(repeating: "🧪", count: 24) + " ", for: key(1))
        try labels.set(String(repeating: " ", count: 25), for: key(1))
        XCTAssertThrowsError(try labels.set(String(repeating: " ", count: 513), for: key(1)))
        try labels.set("Build", for: key(1, host: "remote"))
        XCTAssertThrowsError(try labels.set("Tests", for: key(1)))
    }

    @MainActor func testWorkspacePaneLabelRetainsRejectedDraftAndCancelsOnDetach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true, displayHost: "build")
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let host = try XCTUnwrap(owner.window)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        let first = try XCTUnwrap(owner.focusedTerminal)
        owner.editWorkspacePaneLabel()
        let editor = try XCTUnwrap(owner.paneLabelEditor)
        let prompt = editor.prompt
        XCTAssertEqual(prompt.messageText, "Label native @ build · Pane 1")
        XCTAssertEqual(first.accessibilityLabel(), "Pane 1, SSH workspace native on build")
        let field = editor.field
        for _ in 0..<100 where field.currentEditor() == nil { try await Task.sleep(for: .milliseconds(10)) }
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(prompt.window.firstResponder === input)
        let elements = AgentAccessibilityAuditTests.elements(of: prompt.window)
        AgentAccessibilityAuditTests.assertEveryControlIsNamed(elements)
        let spoken = AgentAccessibilityAuditTests.spoken(elements)
        for text in ["Workspace pane label", "Save Label", "Cancel"] {
            XCTAssertTrue(spoken.contains(text), "\(text) is readable: \(spoken)")
        }
        input.insertText("[reserved]", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.hint.stringValue.contains("brackets"))
        XCTAssertTrue(AgentAccessibilityAuditTests.elements(of: prompt.window).contains {
            $0.label == "Workspace pane label" && $0.help.contains("brackets")
        })
        XCTAssertEqual(editor.save.title, "Save Label")
        XCTAssertFalse(editor.save.isEnabled)
        XCTAssertEqual(field.stringValue, "[reserved]")
        XCTAssertTrue(host.attachedSheet === prompt.window)
        XCTAssertNil(app.workspacePaneLabels.label(for: first.session))
        input.insertText("Compiler", replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        XCTAssertTrue(editor.save.isEnabled)
        host.endSheet(prompt.window, returnCode: .alertFirstButtonReturn)
        for _ in 0..<100 where owner.paneLabelEditor != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(app.workspacePaneLabels.label(for: first.session), "Compiler")
        owner.editWorkspacePaneLabel()
        let draft = try XCTUnwrap(owner.paneLabelEditor?.field)
        XCTAssertEqual(draft.stringValue, "Compiler")
        draft.stringValue = "Lost edit"
        host.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.tabChips.first?.label, "native @ build · Pane 1 [Compiler]")
        XCTAssertNil(owner.paneLabelEditor)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspacePaneLabelFollowsPaneAcrossDetachWithoutChangingTargets() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        let first = try XCTUnwrap(owner.focusedTerminal)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let second = try XCTUnwrap(owner.focusedTerminal)
        XCTAssertFalse(first === second)
        let original = try XCTUnwrap(second.session.workspaceLabel)
        let label = "API 測試"
        func edit(_ controller: TerminalWindow, _ value: String, cancel: Bool = false, move: TerminalView? = nil) async throws {
            let host = try XCTUnwrap(controller.window)
            controller.editWorkspacePaneLabel()
            let field = try XCTUnwrap(controller.paneLabelEditor?.field)
            let sheet = try XCTUnwrap(host.attachedSheet)
            XCTAssertNil(controller.labelTarget)
            field.stringValue = value
            if let move { controller.focus(move) }
            host.endSheet(sheet, returnCode: cancel ? .alertSecondButtonReturn : .alertFirstButtonReturn)
            for _ in 0..<100 where host.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await edit(owner, "wrong pane", move: first)
        XCTAssertNil(app.workspacePaneLabels.label(for: first.session))
        XCTAssertNil(app.workspacePaneLabels.label(for: second.session))
        owner.focus(second)
        try await edit(owner, "  \(label)  ")
        XCTAssertEqual(app.workspacePaneLabels.label(for: second.session), label)
        XCTAssertEqual(owner.tabChips.first?.label, "\(original) [\(label)]")
        XCTAssertEqual(owner.tabChips.first?.toolTip, "\(original) [\(label)]")
        XCTAssertTrue(owner.tabChips.first?.accessibilityLabel()?.contains(label) == true)
        XCTAssertTrue(owner.workspaceBar?.identity.toolTip?.contains(label) == true)
        let bar = try XCTUnwrap(owner.workspaceBar)
        XCTAssertTrue(AgentAccessibilityAuditTests.elements(of: bar).contains {
            $0.label == "Pane 2, local workspace native, 2 of 8 panes, label: \(label)"
        })
        XCTAssertEqual(second.accessibilityLabel(), "Pane 2, local workspace native")
        XCTAssertEqual(second.session.workspaceLabel, original)
        XCTAssertFalse(try XCTUnwrap(owner.window).title.contains(label))
        XCTAssertFalse(String(decoding: try XCTUnwrap(WorkspaceDiagnostics(window: owner)).encoded(), as: UTF8.self).contains(label))
        owner.showFind(first)
        XCTAssertTrue(owner.focusedTerminal === first)
        XCTAssertTrue(AgentAccessibilityAuditTests.elements(of: try XCTUnwrap(owner.window)).contains {
            $0.label == "Find in scrollback"
        })
        XCTAssertEqual(owner.tabChips.first?.label, first.session.workspaceLabel)
        XCTAssertNil(owner.tabChips.first?.toolTip)
        owner.closeFind()
        owner.focus(first)
        XCTAssertFalse(try XCTUnwrap(owner.tabChips.first).label.contains(label))
        owner.focus(second)
        owner.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let live = try XCTUnwrap(restored.focusedTerminal)
        XCTAssertNotEqual(live.session.id, second.session.id)
        XCTAssertEqual(restored.tabChips.first?.label, "\(original) [\(label)]")
        let overview = AgentOverviewController(source: { app.windows }) { _, _ in }
        defer { overview.close() }
        overview.search.stringValue = "測試"
        overview.refresh()
        XCTAssertEqual(overview.entries.map(\.row.sessionID), [live.session.id])
        try await edit(restored, "Other", cancel: true)
        XCTAssertEqual(app.workspacePaneLabels.label(for: live.session), label)
        try await edit(restored, "  ")
        XCTAssertNil(app.workspacePaneLabels.label(for: live.session))
        XCTAssertEqual(restored.tabChips.first?.label, original)
        overview.refresh()
        XCTAssertTrue(overview.entries.isEmpty)
        try await edit(restored, "finished")
        restored.perform(.closePane)
        let host = try XCTUnwrap(restored.window)
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(restored, count: 1)
        XCTAssertNil(app.workspacePaneLabels.label(for: live.session))
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testFailedRestoreReleasesTheWriterIncludingSessionsWithNoView() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(window.workspace)
        try await waitForLayout(window, count: 1)
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        window.window?.close()
        let opened = try await reopen(helper: helper, env: env, target: target)
        let layout = try XCTUnwrap(opened.layout)
        let malformed = WorkspaceOpening(layout: layout, sessions: opened.sessions.reversed())
        XCTAssertThrowsError(try app.showWorkspaceTerminal(malformed))
        XCTAssertTrue(app.windows.isEmpty)
        // Hold every session alive so a deinitializer cannot mask a leaked writer.
        XCTAssertTrue(opened.sessions.allSatisfy(\.workspaceDisconnected))
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.workspaceLayout()?.ids, layout.ids)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testClosingDuringAddDetachesWithoutRetryingOrLosingTheOriginalShell() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(window.workspace)
        let first = try XCTUnwrap(window.active)
        _ = try await waitForScreen(first) { !$0.exited }
        first.send("printf '\\np=%d!\\n' \"$$\"\r")
        let snapshot = try await waitForScreen(first) { Self.pid($0) != nil }
        let pid = try XCTUnwrap(Self.pid(snapshot))
        window.perform(.newTab)
        XCTAssertTrue(window.workspaceEditing)
        window.window?.close()
        XCTAssertTrue(first.session.workspaceDisconnected)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        // The daemon may already have accepted the edit at the instant of close.
        XCTAssertTrue([[UInt32(1)], [1, 2]].contains(restored.workspaceLayout()?.ids ?? []))
        let original = try XCTUnwrap(restored.panes.first?.terminal)
        _ = try await waitForScreen(original) { Self.pid($0) == pid }
        let session = original.session
        _ = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertTrue(restored.panes.allSatisfy { $0.terminal.session.workspaceDisconnected })
    }

    @MainActor func testAddingASplitPreservesExistingRelativeWidthsAcrossReattach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.last), target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        owner.perform(.split)
        try await waitForLayout(owner, count: 2)
        let row = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? NSSplitView)
        row.setPosition(row.bounds.width * 0.30, ofDividerAt: 0)
        owner.window?.layoutIfNeeded()
        let before = try XCTUnwrap(owner.workspaceLayout()?.tabs.first?.weights)
        let pair = row.arrangedSubviews.map(\.frame.width)
        let ratio = pair[0] / (pair[0] + pair[1])
        XCTAssertEqual(ratio, 0.30, accuracy: 0.01)
        // Trigger the structural edit before the ordinary divider debounce.
        owner.perform(.split)
        try await waitForLayout(owner, count: 3)
        func check(_ window: TerminalWindow) throws {
            let layout = try XCTUnwrap(window.workspaceLayout())
            XCTAssertEqual(layout.selected, 3)
            let weights = try XCTUnwrap(layout.tabs.first?.weights)
            XCTAssertEqual(Array(weights.prefix(2)), before)
            let split = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
            let widths = split.arrangedSubviews.map(\.frame.width)
            guard widths.count == 3 else { return XCTFail("Expected a third split.") }
            XCTAssertEqual(widths[0] / (widths[0] + widths[1]), ratio, accuracy: 0.01)
            XCTAssertEqual(widths[2] / widths.reduce(0, +), 1.0 / 3.0, accuracy: 0.01)
        }
        try check(owner)
        owner.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        try check(restored)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    // Keep the interactive prompt short during intentional divider and tab
    // moves. When a wrapped prompt fits on one line again, /bin/sh can move
    // up a row to repaint it and overwrite the output we want to check.
    @MainActor private func recordSplitShells(_ views: [TerminalView]) async throws -> [UInt32: Int] {
        for view in views {
            let id = try XCTUnwrap(view.session.workspacePane?.id)
            view.send("PS1='$ '; printf '\\np=%d!\\n%s%s\\n' \"$$\" 分頁 \(id)\r")
        }
        var pids: [UInt32: Int] = [:]
        for view in views {
            let id = try XCTUnwrap(view.session.workspacePane?.id)
            let screen = try await waitForScreen(view) {
                $0.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "分頁\(id)" }
            }
            pids[id] = try XCTUnwrap(Self.pid(screen))
        }
        XCTAssertEqual(Set(pids.values).count, views.count)
        return pids
    }

    @MainActor private func checkSplitShells(_ window: TerminalWindow, _ pids: [UInt32: Int],
                                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let selected = try XCTUnwrap(window.active)
        let views = window.panes.map(\.terminal)
        let ids = try views.map { try XCTUnwrap($0.session.workspacePane?.id) }
        XCTAssertEqual(ids.sorted(), pids.keys.sorted(), file: file, line: line)
        for (view, id) in zip(views, ids) {
            let pid = try XCTUnwrap(pids[id])
            func retained(_ screen: Snapshot) -> Bool {
                Self.pid(screen) == pid && screen.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "分頁\(id)" }
            }
            func answered(_ screen: Snapshot) -> Bool {
                screen.lines.contains { $0.trimmingCharacters(in: .whitespaces) == "r\(id)=\(pid)!" }
            }
            let before = try await waitForScreen(view, file: file, line: line, until: retained)
            XCTAssertFalse(answered(before), file: file, line: line)
            // A cached snapshot cannot answer a fresh request with the original PID.
            view.send("printf '\\nr%s=%d!\\n' \(id) \"$$\"\r")
            let after = try await waitForScreen(view, file: file, line: line, until: answered)
            XCTAssertTrue(retained(after), "Lost earlier output in pane \(id)", file: file, line: line)
        }
        XCTAssertTrue(window.active === selected, file: file, line: line)
    }

    @MainActor func testHiddenTabKeepsDividerSharesAndFiveShellsStayDistinctAcrossReattach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(window.workspace)
        window.window?.setContentSize(NSSize(width: 768, height: 542))
        window.window?.layoutIfNeeded()
        try await waitForLayout(window, count: 1)
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        let hidden = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        hidden.setPosition(hidden.bounds.width * 0.28, ofDividerAt: 0)
        window.window?.layoutIfNeeded()
        // Wait for the PTY to accept the new width before typing. A shell
        // still redrawing its prompt on SIGWINCH can repaint the next line.
        func waitForVisibleWidths() async throws {
            for pane in window.panes where pane.terminal.window != nil {
                let view = pane.terminal
                let cols = min(512, max(2, Int((view.bounds.width - 16) / view.cellSize.width)))
                _ = try await waitForScreen(view) { $0.cols == cols }
            }
        }
        try await waitForVisibleWidths()
        // The last responder used to construct this tab was its right
        // pane. The saved target for subsequent keystrokes is the left.
        window.focusAdjacentPane(-1)
        XCTAssertEqual(window.active?.session.workspacePane?.id, 1)
        window.perform(.newTab)
        try await waitForLayout(window, count: 3)
        window.perform(.split)
        try await waitForLayout(window, count: 4)
        window.perform(.split)
        try await waitForLayout(window, count: 5)
        let active = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        active.setPosition(active.bounds.width * 0.19, ofDividerAt: 0)
        active.setPosition(active.bounds.width * 0.61, ofDividerAt: 1)
        window.window?.layoutIfNeeded()
        try await waitForVisibleWidths()
        let pids = try await recordSplitShells(window.panes.map(\.terminal))
        XCTAssertEqual(pids.count, 5)
        // An offscreen split may temporarily have no measurable content
        // while AppKit is changing the window geometry.
        hidden.frame.size.width = 0
        for pane in hidden.arrangedSubviews { pane.frame.size.width = 0 }
        let saved = try XCTUnwrap(window.workspaceLayout())
        XCTAssertEqual(saved.windowSize, .init(width: 768, height: 542))
        XCTAssertEqual(saved.selected, 5)
        XCTAssertEqual(saved.tabs[0].focused, 1)
        XCTAssertEqual(Double(saved.tabs[0].weights[0]), 280_000, accuracy: 12_000)
        XCTAssertEqual(Double(saved.tabs[1].weights[0]), 190_000, accuracy: 12_000)
        XCTAssertEqual(Double(saved.tabs[1].weights[1]), 420_000, accuracy: 12_000)
        window.window?.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 5)
        restored.selectTab(at: 0)
        restored.window?.layoutIfNeeded()
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 1)
        let layout = try XCTUnwrap(restored.workspaceLayout())
        XCTAssertEqual(layout.selected, 1)
        XCTAssertEqual(layout.ids, [1, 2, 3, 4, 5])
        XCTAssertEqual(Double(layout.tabs[0].weights[0]), 280_000, accuracy: 12_000)
        XCTAssertEqual(Double(layout.tabs[1].weights[0]), 190_000, accuracy: 12_000)
        XCTAssertEqual(Double(layout.tabs[1].weights[1]), 420_000, accuracy: 12_000)
        restored.selectTab(at: 1)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 5)
        try await checkSplitShells(restored, pids)
        let session = try XCTUnwrap(restored.active).session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testRestoringUnequalWidthsMovesDividersPastTheirInitialNeighbors() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let first = try XCTUnwrap(app.windows.last), target = try XCTUnwrap(first.workspace)
        try await waitForLayout(first, count: 1)
        for count in 2...4 {
            first.perform(.split)
            try await waitForLayout(first, count: count)
        }
        first.window?.close()
        // A divider may have to move past another divider's initial position.
        // Inspect the actual frame, not just the proportions in the saved layout.
        for weights: [UInt32] in [[7, 1, 1, 1], [1, 1, 1, 7], [4, 1, 1, 4]] {
            let opening = try await reopen(helper: helper, env: env, target: target)
            let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
            let saved = WorkspaceLayout(selected: 4, tabs: [.init(panes: [1, 2, 3, 4], focused: 4, weights: weights)])
            try await Task.detached { try writer.save(saved) }.value
            opening.discard()
            let restored = try await reattach(app, helper: helper, env: env, target: target)
            let split = try XCTUnwrap(restored.tabs.selectedTabViewItem?.view as? NSSplitView)
            let available = split.bounds.width - 3 * split.dividerThickness
            XCTAssertGreaterThan(available, 100)
            XCTAssertEqual(restored.workspaceLayout(), saved)
            XCTAssertEqual(split.arrangedSubviews.count, 4)
            // Vary the overlay after restoring the dividers. AppKit must keep
            // their positions without a second request to restore the layout.
            let frames = split.arrangedSubviews.map(\.frame)
            for kind in [PaneStatus.Kind.agent, .problem, .program] {
                restored.panes.forEach { $0.receive(PaneStatus(text: String(repeating: "status ", count: 32), kind: kind)) }
                restored.window?.layoutIfNeeded()
                XCTAssertEqual(split.arrangedSubviews.map(\.frame), frames)
                XCTAssertEqual(restored.workspaceLayout(), saved)
            }
            for (view, weight) in zip(split.arrangedSubviews, weights) {
                XCTAssertEqual(view.frame.width, available * CGFloat(weight) / 10, accuracy: 1, "\(weights)")
            }
            restored.window?.close()
        }
        let final = try await reopen(helper: helper, env: env, target: target)
        let session = try XCTUnwrap(final.sessions.first)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testRestoringRoundedDividersPreservesTheOriginalSharesUntilDragged() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let first = try XCTUnwrap(app.windows.first)
        let target = try XCTUnwrap(first.workspace)
        try await waitForLayout(first, count: 1)
        first.perform(.split)
        try await waitForLayout(first, count: 2)
        first.window?.close()
        let opening = try await reopen(helper: helper, env: env, target: target)
        let writer = try XCTUnwrap(opening.sessions.first?.workspacePane?.attachment)
        // These proportions cannot be exactly represented at most widths.
        let original = WorkspaceLayout(selected: 1, tabs: [.init(panes: [1, 2], focused: 1, weights: [31, 19])])
        try await Task.detached { try writer.save(original) }.value
        opening.discard()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let split = try XCTUnwrap(restored.tabs.selectedTabViewItem?.view as? NSSplitView)
        let available = split.bounds.width - split.dividerThickness
        XCTAssertGreaterThan(available, 100)
        XCTAssertEqual(split.arrangedSubviews[0].frame.width, available * 0.62, accuracy: 1)
        XCTAssertEqual(restored.workspaceLayout(), original)
        restored.window?.close()
        let reopened = try await reopen(helper: helper, env: env, target: target)
        XCTAssertEqual(reopened.layout, original)
        try app.showWorkspaceTerminal(reopened)
        let edited = try XCTUnwrap(app.windows.last)
        try await waitForLayout(edited, count: 2)
        let divider = try XCTUnwrap(edited.tabs.selectedTabViewItem?.view as? NSSplitView)
        let initial = divider.arrangedSubviews[0].frame.maxX
        divider.setPosition(divider.bounds.width * 0.41, ofDividerAt: 0)
        edited.window?.layoutIfNeeded()
        let changed = try XCTUnwrap(edited.workspaceLayout())
        XCTAssertEqual(Double(changed.tabs[0].weights[0]), 410_000, accuracy: 12_000)
        // Dragging back to the exact restored pixel must invalidate the
        // last edited ratio, even if it matches a cached frame.
        divider.setPosition(initial, ofDividerAt: 0)
        edited.window?.layoutIfNeeded()
        let returned = try XCTUnwrap(edited.workspaceLayout())
        let shares = returned.tabs[0].weights.map(Double.init)
        XCTAssertEqual(shares[0] / shares.reduce(0, +), 0.62, accuracy: 0.002)
        edited.window?.close()
        let final = try await reopen(helper: helper, env: env, target: target)
        XCTAssertEqual(final.layout, returned)
        let session = try XCTUnwrap(final.sessions.first)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testMovingWorkspacePanePreservesFindFocusAndOriginalProcessesAcrossImmediateDetach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.last)
        let host = try XCTUnwrap(owner.window)
        let target = try XCTUnwrap(owner.workspace)
        try await waitForLayout(owner, count: 1)
        for move in WorkspacePaneMove.allCases { XCTAssertFalse(owner.moveWorkspacePane(move)) }
        for count in 2...4 {
            owner.perform(count == 4 ? .newTab : .split)
            XCTAssertFalse(owner.moveWorkspacePane(.newTab))
            try await waitForLayout(owner, count: count)
        }
        let views = owner.panes.map(\.terminal)
        let pids = try await recordSplitShells(views)
        XCTAssertEqual(pids.count, 4)
        let moved = views[1]
        owner.focus(moved)
        let split = try XCTUnwrap(owner.tabs.selectedTabViewItem?.view as? NSSplitView)
        split.setPosition(split.bounds.width * 0.2, ofDividerAt: 0)
        host.layoutIfNeeded()
        let initial = try XCTUnwrap(owner.workspaceLayout())
        let expected = try XCTUnwrap(initial.movingSelectedPane(.newTab))
        owner.showFind(moved)
        let editor = try XCTUnwrap(owner.findBar.field.currentEditor())
        owner.findQuery = "分頁2"
        XCTAssertTrue(owner.moveWorkspacePane(.newTab))
        XCTAssertEqual(owner.workspaceLayout(), expected)
        XCTAssertTrue(owner.active === moved)
        XCTAssertTrue(host.firstResponder === editor)
        XCTAssertEqual(owner.findQuery, "分頁2")
        owner.closeFind()
        XCTAssertTrue(host.firstResponder === moved)
        owner.selectAdjacentTab(-1)
        XCTAssertTrue(owner.active === views[2])
        owner.selectAdjacentTab(1)
        XCTAssertTrue(owner.active === moved)
        XCTAssertTrue(owner.moveWorkspacePane(.right))
        XCTAssertEqual(owner.workspaceLayout()?.tabs.map(\.panes), [[1, 3], [4, 2]])
        XCTAssertTrue(owner.active === moved)
        XCTAssertTrue(host.firstResponder === moved)
        XCTAssertFalse(owner.canMoveWorkspacePane(.right))
        XCTAssertTrue(owner.moveWorkspacePane(.left))
        let saved = try XCTUnwrap(owner.workspaceLayout())
        XCTAssertEqual(saved.tabs.map(\.panes), [[1, 3, 2], [4]])
        XCTAssertEqual(saved.selected, 2)
        XCTAssertTrue(owner.active === moved)
        XCTAssertTrue(host.firstResponder === moved)
        XCTAssertTrue(owner.panes.allSatisfy { pane in views.contains(where: { $0 === pane.terminal }) })
        // The final move has not yet reached the coalesced save timer.
        host.close()
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.workspaceLayout(), saved)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 2)
        XCTAssertTrue(restored.window?.firstResponder === restored.active)
        try await checkSplitShells(restored, pids)
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testTabsSplitsReorderAndDividerPositionsReturnWithOriginalShells() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let window = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(window.workspace)
        try await waitForLayout(window, count: 1)
        window.perform(.split)
        try await waitForLayout(window, count: 2)
        let left = window.panes[0].terminal, right = window.panes[1].terminal
        XCTAssertEqual(left.session.workspacePane?.id, 1)
        XCTAssertEqual(right.session.workspacePane?.id, 2)
        XCTAssertEqual(window.active?.session.workspacePane?.id, 2)
        window.perform(.newTab)
        try await waitForLayout(window, count: 3)
        let single = try XCTUnwrap(window.active)
        XCTAssertEqual(single.session.workspacePane?.id, 3)
        XCTAssertEqual(window.tabs.numberOfTabViewItems, 2)
        XCTAssertFalse(window.allowsTabTransfer)
        let pids = try await recordSplitShells([left, right, single])
        XCTAssertEqual(pids.count, 3)
        for _ in 0..<200 where window.panes.contains(where: { !$0.terminal.hasWorkspaceUpdateSource }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.panes.allSatisfy { $0.terminal.hasWorkspaceUpdateSource })
        XCTAssertTrue(window.canMoveSelectedTab(.moveTabLeft))
        window.perform(.moveTabLeft)
        XCTAssertFalse(window.canMoveSelectedTab(.moveTabLeft))
        XCTAssertTrue(window.active === single)
        window.focus(right)
        window.window?.layoutIfNeeded()
        let split = try XCTUnwrap(window.tabs.selectedTabViewItem?.view as? NSSplitView)
        split.setPosition(split.bounds.width * 0.32, ofDividerAt: 0)
        window.window?.layoutIfNeeded()
        let measured = try XCTUnwrap(window.workspaceLayout())
        XCTAssertEqual(measured.ids, [3, 1, 2])
        XCTAssertEqual(measured.selected, 2)
        XCTAssertEqual(Double(measured.tabs[1].weights[0]), 320_000, accuracy: 12_000)
        window.showFind(right)
        let editor = try XCTUnwrap(window.findBar.field.currentEditor())
        window.perform(.moveTabLeft)
        XCTAssertEqual(window.workspaceLayout()?.ids, [1, 2, 3])
        XCTAssertTrue(window.active === right)
        XCTAssertTrue(window.window?.firstResponder === editor)
        window.perform(.moveTabRight)
        XCTAssertEqual(window.workspaceLayout(), measured)
        XCTAssertTrue(window.window?.firstResponder === editor)
        window.closeFind()
        XCTAssertTrue(window.window?.firstResponder === right)
        // Close immediately, before the coalesced save timer can fire.
        window.window?.close()
        XCTAssertTrue([left, right, single].allSatisfy { $0.session.workspaceDisconnected })
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let layout = try XCTUnwrap(restored.workspaceLayout())
        XCTAssertEqual(layout.ids, measured.ids)
        XCTAssertEqual(layout.selected, measured.selected)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 2)
        XCTAssertEqual(Double(layout.tabs[1].weights[0]), Double(measured.tabs[1].weights[0]), accuracy: 12_000)
        try await checkSplitShells(restored, pids)
        for view in restored.panes.map(\.terminal) {
            XCTAssertFalse(view.session.acceptsLocalAgentRequests)
        }
        let host = try XCTUnwrap(restored.window)
        restored.perform(.closePane)
        XCTAssertNotNil(host.attachedSheet)
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertSecondButtonReturn)
        for _ in 0..<60 where host.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(restored.panes.count, 3)
        restored.perform(.closePane)
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(restored, count: 2)
        XCTAssertEqual(restored.workspaceLayout()?.ids, [3, 1])
        let other = try XCTUnwrap(restored.panes.last?.terminal)
        other.send("printf '\\nkept=%d\\n' \"$$\"\r")
        let pid = try XCTUnwrap(pids[1])
        _ = try await waitForScreen(other) { $0.lines.contains { $0.hasPrefix("kept=\(pid)") } }
        restored.closeTab(restored.tabs.tabViewItems[0])
        host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
        try await waitForLayout(restored, count: 1)
        XCTAssertEqual(restored.workspaceLayout()?.ids, [1])
        restored.perform(.closePane)
        XCTAssertTrue(app.windows.isEmpty)
        let last = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(last.workspaceLayout()?.ids, [1])
        let session = try XCTUnwrap(last.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testWorkspaceIntentsListFocusAndReadOnlyStatusExpireOnReattach() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        let previous = NSApp.delegate
        NSApp.delegate = app
        defer {
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
        }
        let window = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(window.workspace)
        try await waitForLayout(window, count: 1)
        let first = try XCTUnwrap(window.active)
        first.send("printf '\\033]2;PRIVATE_TITLE\\007PRIVATE_TEXT\\n'\r")
        _ = try await waitForScreen(first) { $0.title == "PRIVATE_TITLE" }
        window.perform(.newTab)
        try await waitForLayout(window, count: 2)
        let second = try XCTUnwrap(window.active)
        let listed = try await ListWorkspacePanesIntent().perform()
        let entities = try XCTUnwrap(listed.value)
        XCTAssertEqual(entities.map(\.name), ["native · Pane 1", "native · Pane 2"])
        XCTAssertTrue(entities.allSatisfy { $0.connection == "This Mac" && $0.state == "Attached" })
        XCTAssertTrue(window.active === second)
        XCTAssertEqual(first.appEntityIdentifier, EntityIdentifier(for: entities[0]))
        XCTAssertTrue(try app.terminalEntities().isEmpty)
        let query = WorkspacePaneEntityQuery()
        let hits = try await query.entities(matching: "PANE 1")
        XCTAssertEqual(hits.map(\.id), [entities[0].id])
        let ordered = try await query.entities(for: [entities[1].id, "detached", entities[0].id])
        XCTAssertEqual(ordered.map(\.id), entities.map(\.id).reversed())
        let oversized = try await query.entities(matching: String(repeating: "x", count: 513))
        XCTAssertTrue(oversized.isEmpty)
        do {
            _ = try await query.entities(for: Array(repeating: entities[0].id, count: 257))
            XCTFail("An oversized batch must not silently lose references")
        } catch { XCTAssertTrue(error.localizedDescription.contains("256")) }
        let focus = FocusWorkspacePaneIntent()
        focus.pane = entities[0]
        _ = try await focus.perform()
        XCTAssertTrue(window.active === first)
        let status = GetWorkspacePaneStatusIntent()
        status.pane = WorkspacePaneEntity(id: entities[0].id, name: "STALE", connection: "SSH", state: "Verified success")
        first.send("exit 7\r")
        _ = try await waitForScreen(first) { $0.exited }
        window.focus(second)
        let result = try await status.perform()
        XCTAssertEqual(result.value?.state, "Shell exited")
        XCTAssertEqual(result.value?.name, entities[0].name)
        XCTAssertTrue(window.active === second)
        let command = RequestCommandIntent()
        command.terminal = TerminalEntity(id: entities[1].id, name: "Invalid",
                                          paneLocation: "Window 1, Tab 1, Pane 1", reportedStatus: "Idle")
        command.command = "echo refused"
        do { _ = try await command.perform(); XCTFail("Workspace entities must not target commands") }
        catch { XCTAssertNil(window.window?.attachedSheet) }
        let cancelled = Task { @MainActor in _ = try await focus.perform() }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled focus must not run") } catch is CancellationError {}
        XCTAssertTrue(window.active === second)
        window.window?.close()
        let empty = try await query.allEntities()
        XCTAssertTrue(empty.isEmpty)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        let old = try await query.entities(for: entities.map(\.id))
        XCTAssertTrue(old.isEmpty)
        let fresh = try await query.suggestedEntities()
        XCTAssertEqual(fresh.map(\.name), entities.map(\.name))
        do { _ = try await focus.perform(); XCTFail("The prior attachment must be unavailable") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer attached")) }
        do { _ = try await status.perform(); XCTFail("The prior attachment must be unavailable") }
        catch { XCTAssertTrue(error.localizedDescription.contains("no longer attached")) }
        let session = try XCTUnwrap(restored.active?.session)
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testShortcutsWorkspaceSearchKeepsTheEntirePaneNumber() async throws {
        let (app, _, _) = try await newWorkspace(layouts: true)
        let previous = NSApp.delegate
        NSApp.delegate = app
        defer {
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
        }
        let window = try XCTUnwrap(app.windows.last)
        let host = try XCTUnwrap(window.window)
        try await waitForLayout(window, count: 1)
        let first = try XCTUnwrap(window.active)
        for id in 2...10 {
            window.perform(.newTab)
            try await waitForLayout(window, count: 2)
            XCTAssertEqual(window.active?.session.workspacePane?.id, UInt32(id))
            if id < 10 {
                window.perform(.closePane)
                host.endSheet(try XCTUnwrap(host.attachedSheet), returnCode: .alertFirstButtonReturn)
                try await waitForLayout(window, count: 1)
            }
        }
        let last = try XCTUnwrap(window.active)
        let query = WorkspacePaneEntityQuery()
        let both = try await query.entities(matching: "NATIVE")
        XCTAssertEqual(both.map(\.name), ["native · Pane 1", "native · Pane 10"])
        for label in ["Pane 1", "native · Pane 1", "  NATIVE · PANE 1  "] {
            let hits = try await query.entities(matching: label)
            XCTAssertEqual(hits.map(\.id), [app.workspaceIntentID(for: first)])
        }
        let tenth = try await query.entities(matching: "Pane 10")
        XCTAssertEqual(tenth.map(\.id), [app.workspaceIntentID(for: last)])
        XCTAssertTrue(window.active === last)
        let session = last.session
        _ = try await Task.detached { try session.endWorkspace() }.value
    }

    @MainActor func testShortcutsExposeOnlyTheWorkspaceNamePaneAndConnectionKindForSSH() async throws {
        // Exercise SSH presentation with a private local fixture transport.
        let (app, _, _) = try await newWorkspace(displayHost: "user@private.example")
        let previous = NSApp.delegate
        NSApp.delegate = app
        defer {
            app.windows.forEach { $0.window?.close() }
            NSApp.delegate = previous
        }
        let terminal = try XCTUnwrap(app.windows.last?.active)
        _ = try await waitForScreen(terminal) { !$0.exited }
        terminal.send("printf '\\033]2;PRIVATE_TITLE\\007PRIVATE_TEXT\\n'\r")
        _ = try await waitForScreen(terminal) { $0.title == "PRIVATE_TITLE" }
        XCTAssertEqual(terminal.accessibilityLabel(), "Pane 1, SSH workspace native on user@private.example")
        let listed = try await ListWorkspacePanesIntent().perform()
        let pane = try XCTUnwrap(listed.value?.first)
        XCTAssertEqual(pane.summary, "native · Pane 1 (SSH). Last observed state: Attached.")
        let data = try await pane.exported(as: .utf8PlainText)
        let exported = try await String(importing: data, contentType: .utf8PlainText)
        XCTAssertEqual(exported, pane.summary)
        XCTAssertTrue(pane.importedContentTypes().isEmpty)
        let query = WorkspacePaneEntityQuery()
        let byName = try await query.entities(matching: pane.name)
        XCTAssertEqual(byName.map(\.id), [pane.id])
        let byIdentifier = try await query.entities(for: [pane.name, exported])
        XCTAssertTrue(byIdentifier.isEmpty)
        for term in ["private.example", "PRIVATE_TITLE", "PRIVATE_TEXT"] {
            let matches = try await query.entities(matching: term)
            XCTAssertTrue(matches.isEmpty)
        }
        XCTAssertFalse(pane.id.contains("private"))
        XCTAssertFalse(pane.id.contains("native"))
        XCTAssertFalse(terminal.session.acceptsLocalAgentRequests)
        XCTAssertTrue(try app.terminalEntities().isEmpty)
        let (other, helper, env) = try await newWorkspace(layouts: true, displayHost: "user@different.example")
        let target = try XCTUnwrap(other.windows.last?.workspace)
        other.windows.last?.window?.close()
        let second = try await reattach(app, helper: helper, env: env, target: target)
        let options = try await WorkspacePaneEntityQuery().allEntities()
        XCTAssertEqual(options.map(\.name), ["native · Pane 1 · Window 1", "native · Pane 1 · Window 2"])
        let together = try await query.entities(matching: "native · Pane 1")
        XCTAssertEqual(together.map(\.id), options.map(\.id))
        let byWindow = try await query.entities(matching: "Window 2")
        XCTAssertEqual(byWindow.map(\.id), [try XCTUnwrap(options.last?.id)])
        let individual = try await query.entities(matching: try XCTUnwrap(options.first?.name))
        XCTAssertEqual(individual.map(\.id), [pane.id])
        XCTAssertEqual(options.first?.id, pane.id)
        XCTAssertFalse(options.contains { $0.summary.contains("example") })
        let selected = try app.resolveWorkspaceIntent(try XCTUnwrap(options.last?.id))
        XCTAssertTrue(selected.0 === second)
        let sibling = try XCTUnwrap(second.active?.session)
        _ = try await Task.detached { try sibling.endWorkspace() }.value
        second.window?.close()
        let session = terminal.session
        _ = try await Task.detached { try session.endWorkspace() }.value
        let closed = try await WorkspacePaneEntityQuery().allEntities()
        XCTAssertTrue(closed.isEmpty)
    }

    func testWorkspaceIntentModesAuthenticationAndInvalidLayouts() throws {
        XCTAssertEqual(AttachWorkspaceIntent.supportedModes, .foreground(.immediate))
        XCTAssertEqual(ListWorkspacePanesIntent.supportedModes, .background)
        XCTAssertEqual(GetWorkspacePaneStatusIntent.supportedModes, .background)
        XCTAssertEqual(FocusWorkspacePaneIntent.supportedModes, .foreground(.immediate))
        for policy in [AttachWorkspaceIntent.authenticationPolicy, ListWorkspacePanesIntent.authenticationPolicy,
                       GetWorkspacePaneStatusIntent.authenticationPolicy,
                       FocusWorkspacePaneIntent.authenticationPolicy] {
            XCTAssertEqual(policy, .requiresLocalDeviceAuthentication)
        }
        typealias Tab = WorkspaceLayout.Tab
        for (selected, tabs) in [
            (UInt32(0), [Tab(panes: [0], focused: 0, weights: [1])]),
            (1, []),
            (1, [Tab(panes: [1, 1], focused: 1, weights: [1, 1])]),
            (1, [Tab(panes: [1, 2], focused: 2, weights: [1, 1])]),
            (1, [Tab(panes: [1, 2], focused: 1, weights: [1])]),
            (1, [Tab(panes: [1], focused: 1, weights: [1_000_001])]),
            (1, [Tab(panes: Array(1...9), focused: 1, weights: Array(repeating: 1, count: 9))]),
        ] { XCTAssertThrowsError(try WorkspaceLayout(selected: selected, tabs: tabs).validate()) }
    }

    static func pid(_ snapshot: Snapshot) -> Int? {
        snapshot.lines.lazy.compactMap { line -> Int? in
            let text = line.trimmingCharacters(in: .whitespaces)
            // A PID prefix cut short by a narrow wrap must never pass as a complete PID.
            guard text.hasPrefix("p="), text.hasSuffix("!"),
                  let pid = Int(text.dropFirst(2).dropLast()), pid > 0, text == "p=\(pid)!" else { return nil }
            return pid
        }.first
    }

    @MainActor func waitForScreen(_ pane: TerminalView, file: StaticString = #filePath, line: UInt = #line,
                                  until ready: (Snapshot) -> Bool) async throws -> Snapshot {
        for _ in 0..<200 {
            pane.poll()
            if let snapshot = pane.snapshot, ready(snapshot) { return snapshot }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let id = pane.session.workspacePane.map { String($0.id) } ?? "single"
        let size = pane.snapshot.map { "\($0.cols)×\($0.rows)" } ?? "no snapshot"
        let state = pane.workspaceDisplayState?.rawValue ?? "unknown"
        let failure = "Timed out waiting for workspace pane \(id) (\(size), \(state), disconnected \(pane.workspaceDisconnectReported))."
        XCTFail(failure, file: file, line: line)
        throw AkittyError.core(failure)
    }
}
