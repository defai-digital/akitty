import XCTest
import Foundation
import AgentIPC
@testable import AkittyMCP
import MCP

final class TerminalToolsTests: XCTestCase {
    private func socketDirectory() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp/akitty-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    func testSurfaceAndAnnotations() {
        XCTAssertEqual(TerminalTools.tools.map(\.name), ["list_panes", "request_command", "request_status", "new_pane"])
        XCTAssertEqual(TerminalTools.tools[0].annotations.readOnlyHint, true)
        XCTAssertEqual(TerminalTools.tools[1].annotations.destructiveHint, true)
        XCTAssertEqual(TerminalTools.tools[1].annotations.idempotentHint, false)
        XCTAssertEqual(TerminalTools.tools[3].annotations.idempotentHint, false)
    }

    func testValidationPreservesExactCommandAndRejectsBadArguments() throws {
        let command = "printf '%s' 'quotes \" $() ; & | > < \\ and 中文'"
        let data = try TerminalTools.payload(.init(name: "request_command", arguments: ["pane": "launch/1", "command": .string(command)]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["command"] as? String, command)
        let invalid: [[String: Value]] = [[:], ["pane": "x"], ["pane": "x", "command": "pwd", "approval": true],
            ["pane": true, "command": "pwd"], ["pane": "", "command": "pwd"],
            ["pane": "x", "command": ""], ["pane": "x", "command": "  "],
            ["pane": "x", "command": "pwd\nls"], ["pane": "x", "command": "\u{0}"],
            ["pane": "x", "command": "pwd\u{200b}"],
            ["pane": "x", "command": .string(String(repeating: "a", count: 4097))],
            ["pane": "x", "command": .string(String(repeating: "中", count: 1366))]]
        for arguments in invalid { XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_command", arguments: arguments))) }
        XCTAssertNoThrow(try TerminalTools.payload(.init(name: "request_command", arguments: ["pane": "x", "command": .string(String(repeating: "a", count: 4096))])))
        XCTAssertNoThrow(try TerminalTools.payload(.init(name: "list_panes", arguments: ["offset": 96])))
        for offset: Value in [true, -1, 97, 1.5, "0", .null] {
            XCTAssertThrowsError(try TerminalTools.payload(.init(name: "list_panes", arguments: ["offset": offset])))
        }
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "list_panes", arguments: ["actor": "agent"])))
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "control_reclaim")))
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "new_pane", arguments: ["command": "pwd"])))
        let open = try XCTUnwrap(JSONSerialization.jsonObject(with: TerminalTools.payload(.init(name: "new_pane"))) as? [String: Any])
        XCTAssertEqual(open["op"] as? String, "new_pane")
    }

    func testRequestIDAndStatusPayloads() throws {
        let data = try TerminalTools.payload(.init(name: "request_command", arguments: ["pane": "x", "command": "pwd", "request_id": "job-1.a:b_c"]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["request_id"] as? String, "job-1.a:b_c")
        let status = try XCTUnwrap(JSONSerialization.jsonObject(with: TerminalTools.payload(.init(name: "request_status", arguments: ["request_id": "job-1"]))) as? [String: Any])
        XCTAssertEqual(status["op"] as? String, "status"); XCTAssertEqual(status["request_id"] as? String, "job-1")
        for bad: Value in ["", "has space", "slash/no", .string(String(repeating: "a", count: 65)), 7, true] {
            XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_command", arguments: ["pane": "x", "command": "pwd", "request_id": bad])))
            XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_status", arguments: ["request_id": bad])))
        }
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_status", arguments: [:])))
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_status", arguments: ["request_id": "a", "pane": "x"])))
        XCTAssertEqual(TerminalTools.tools[2].annotations.readOnlyHint, true)
    }

    func testTrustCredentialComesOnlyFromBridgeConfigurationAndOnlyForCommandRequests() throws {
        let arguments: [String: Value] = ["pane": "p/1", "command": "pwd"]
        let data = try TerminalTools.payload(.init(name: "request_command", arguments: arguments), trustToken: "fixture-token")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["trust_token"] as? String, "fixture-token")
        let injected = arguments.merging(["trust_token": "injected"]) { _, new in new }
        XCTAssertThrowsError(try TerminalTools.payload(.init(name: "request_command", arguments: injected), trustToken: "fixture-token"))
        for params in [CallTool.Parameters(name: "new_pane"), .init(name: "list_panes"), .init(name: "request_status", arguments: ["request_id": "test"])] {
            let data = try TerminalTools.payload(params, trustToken: "fixture-token")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(object["trust_token"])
        }
    }

    func testNewPaneReturnsNativeReceiptAndRejectsMissingReadiness() async throws {
        for readiness in [true, false] {
            let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let path = root.appendingPathComponent("requests.sock").path
            let server = LocalRequestServer(path: path), count = Counter()
            try server.start { _, _ in
                await count.increment()
                let data = readiness ? #"{"pane":"launch/2","shell_ready":false}"# : #"{"pane":"launch/2"}"#
                return Data("{\"version\":1,\"ok\":true,\"data\":\(data)}".utf8)
            }
            defer { server.stop() }
            let tools = TerminalTools(path: path); defer { tools.stop() }
            let receipt = try await tools.call(.init(name: "new_pane"))
            XCTAssertEqual(receipt.isError, !readiness)
            if readiness {
                XCTAssertEqual(receipt.structuredContent?.objectValue?["data"]?.objectValue?["pane"], "launch/2")
            }
            let attempts = await count.value
            XCTAssertEqual(attempts, 1)
        }
    }

    func testDifferentPanesWaitTogetherAndSamePaneStaysBusy() async throws {
        let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("requests.sock").path
        let server = LocalRequestServer(path: path), count = Counter(), gate = Counter()
        try server.start { _, peer in
            await count.increment()
            // Hold every request until the test opens the gate, as an approval queue would.
            while await gate.value == 0 && peer.connected { try? await Task.sleep(for: .milliseconds(5)) }
            return Data("{\"version\":1,\"ok\":false,\"error\":\"Command execution denied.\",\"request_id\":\"r\"}".utf8)
        }
        defer { server.stop() }
        let tools = TerminalTools(path: path); defer { tools.stop() }
        let first = Task { try await tools.call(.init(name: "request_command", arguments: ["pane": "p/1", "command": "pwd"])) }
        let second = Task { try await tools.call(.init(name: "request_command", arguments: ["pane": "p/2", "command": "pwd"])) }
        try await waitUntil { await count.value == 2 }
        XCTAssertEqual(server.activeRequestCount, 2, "the server must hold requests for two panes at once")
        for alias in [" p/1 ", "p\\/1"] {
            let busy = try await tools.call(.init(name: "request_command", arguments: ["pane": .string(alias), "command": "ls"]))
            XCTAssertEqual(busy.isError, true, alias)
        }
        let value = await count.value
        XCTAssertEqual(value, 2, "a same-pane overlap is rejected locally and never sent")
        var more: [Task<CallTool.Result, Error>] = []
        for index in 3...TerminalTools.concurrentRequestLimit {
            more.append(Task { try await tools.call(.init(name: "request_command", arguments: ["pane": .string("p/\(index)"), "command": "pwd"])) })
        }
        try await waitUntil { await count.value == TerminalTools.concurrentRequestLimit }
        let over = try await tools.call(.init(name: "request_command", arguments: ["pane": "p/99", "command": "pwd"]))
        XCTAssertEqual(over.isError, true)
        let afterLimit = await count.value
        XCTAssertEqual(afterLimit, TerminalTools.concurrentRequestLimit, "the call beyond the bridge limit is never sent")
        await gate.increment()
        let results = try await [first.value, second.value]
        XCTAssertTrue(results.allSatisfy { $0.isError == true })
        for task in more { let result = try await task.value; XCTAssertEqual(result.isError, true) }
    }

    func testDisabledServiceDoesNotClaimSuccessOrRetry() async throws {
        let tools = TerminalTools(path: "/tmp/akitty-absent-\(UUID().uuidString)")
        let result = try await tools.call(.init(name: "request_command", arguments: ["pane": "x", "command": "pwd"]))
        XCTAssertEqual(result.isError, true)
        XCTAssertEqual(result.structuredContent?.objectValue?["automatic_retry_allowed"], false)
        XCTAssertEqual(result.structuredContent?.objectValue?["completion"], "unverified")
    }

    func testSocketPaginationAndDispatchReceiptAreForwardedWithoutRetry() async throws {
        let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("requests.sock").path
        let server = LocalRequestServer(path: path)
        let count = Counter()
        try server.start { data, _ in
            await count.increment()
            let input = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            if input["op"] as? String == "list" {
                let offset = input["offset"] as? Int ?? 0
                return Data("{\"version\":1,\"ok\":true,\"data\":{\"offset\":\(offset),\"next_offset\":\(offset == 0 ? "16" : "null"),\"panes\":[]}}".utf8)
            }
            return Data("{\"version\":1,\"ok\":true,\"data\":{\"accepted\":true,\"input_remains_leased\":true,\"completion_untrusted\":true}}".utf8)
        }
        defer { server.stop(); try? FileManager.default.removeItem(atPath: path + ".lock") }
        let tools = TerminalTools(path: path)
        let first = try await tools.call(.init(name: "list_panes"))
        XCTAssertEqual(first.structuredContent?.objectValue?["data"]?.objectValue?["next_offset"], 16)
        let second = try await tools.call(.init(name: "list_panes", arguments: ["offset": 16]))
        XCTAssertEqual(second.structuredContent?.objectValue?["data"]?.objectValue?["offset"], 16)
        let receipt = try await tools.call(.init(name: "request_command", arguments: ["pane": "test/1", "command": "pwd"]))
        XCTAssertEqual(receipt.isError, false)
        XCTAssertEqual(receipt.structuredContent?.objectValue?["completion"], "unverified")
        XCTAssertEqual(receipt.structuredContent?.objectValue?["automatic_retry_allowed"], false)
        let total = await count.value
        XCTAssertEqual(total, 3)
        tools.stop()
    }

    func testLostReceiptIsOneAttemptAndNeverSuccess() async throws {
        let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("requests.sock").path
        let server = LocalRequestServer(path: path), count = Counter()
        try server.start { _, _ in
            await count.increment()
            return Data("not-json".utf8)
        }
        defer { server.stop(); try? FileManager.default.removeItem(atPath: path + ".lock") }
        let tools = TerminalTools(path: path)
        let result = try await tools.call(.init(name: "request_command", arguments: ["pane": "x", "command": "pwd"]))
        XCTAssertEqual(result.isError, true)
        XCTAssertEqual(result.structuredContent?.objectValue?["automatic_retry_allowed"], false)
        let total = await count.value
        XCTAssertEqual(total, 1)
    }

    func testMalformedSuccessReceiptsAreErrorsAndNeverRetried() async throws {
        let replies = [
            "{\"version\":1,\"ok\":true}",
            "{\"version\":1,\"ok\":true,\"data\":null}",
            "{\"version\":1,\"ok\":true,\"data\":{}}",
            "{\"version\":1,\"ok\":true,\"data\":{\"accepted\":false,\"completion_untrusted\":true,\"input_remains_leased\":true}}",
            "{\"version\":1,\"ok\":true,\"data\":{\"accepted\":true,\"completion_untrusted\":false,\"input_remains_leased\":true}}",
            "{\"version\":1,\"ok\":true,\"data\":{\"accepted\":true,\"completion_untrusted\":true,\"input_remains_leased\":false}}",
            "{\"version\":1,\"ok\":true,\"data\":{\"accepted\":1,\"completion_untrusted\":true,\"input_remains_leased\":true}}"
        ]
        for reply in replies {
            let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
            let path = root.appendingPathComponent("requests.sock").path
            let server = LocalRequestServer(path: path), count = Counter()
            try server.start { _, _ in await count.increment(); return Data(reply.utf8) }
            defer { server.stop() }
            let tools = TerminalTools(path: path); defer { tools.stop() }
            let result = try await tools.call(.init(name: "request_command", arguments: ["pane": "x", "command": "pwd"]))
            XCTAssertEqual(result.isError, true, reply)
            XCTAssertEqual(result.structuredContent?.objectValue?["completion"], "unverified")
            XCTAssertEqual(result.structuredContent?.objectValue?["automatic_retry_allowed"], false)
            let attempts = await count.value
            XCTAssertEqual(attempts, 1, "malformed receipts must not resend input")
        }
    }

    func testCancellationBusyAndShutdownDisconnectWithoutRetry() async throws {
        // Each case has a fresh server: observing a disconnect does not mean the
        // previous handler has returned and released the server's busy slot.
        for shutdown in [false, true] { try await checkDisconnectWithoutRetry(shutdown: shutdown) }
    }

    private func checkDisconnectWithoutRetry(shutdown: Bool) async throws {
        let root = try socketDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("requests.sock").path
        let server = LocalRequestServer(path: path), count = Counter()
        try server.start { _, peer in
            await count.increment()
            while peer.connected && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            await count.disconnected()
            // Disconnect observation precedes the server's handler cleanup.
            try? await Task.sleep(for: .milliseconds(100))
            return Data("{\"version\":1,\"ok\":false,\"error\":\"cancelled\"}".utf8)
        }
        defer { server.stop() }
        let cancelled = LocalSocketRequest(); cancelled.cancel()
        do { _ = try await cancelled.send(Data("{}".utf8), path: path); XCTFail("pre-cancelled request must not connect") }
        catch is CancellationError {} catch { XCTFail("unexpected error: \(error)") }
        let tools = TerminalTools(path: path); defer { tools.stop() }
        let params = CallTool.Parameters(name: "request_command", arguments: ["pane": "x", "command": "pwd"])
        let pending = Task { try await tools.call(params) }
        try await waitUntil { await count.value == 1 }
        let busy = try await tools.call(params)
        XCTAssertEqual(busy.isError, true)
        if shutdown {
            tools.stop()
            let stopped = try await pending.value
            XCTAssertEqual(stopped.isError, true)
        } else {
            pending.cancel()
            do { _ = try await pending.value; XCTFail("expected cancellation") } catch is CancellationError {}
        }
        try await waitUntil { await count.disconnects == 1 }
        let total = await count.value
        XCTAssertEqual(total, 1, "busy, cancellation, and shutdown must not resend")
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "TerminalToolsTests", code: 1)
    }
}

private actor Counter {
    var value = 0
    var disconnects = 0
    func increment() { value += 1 }
    func disconnected() { disconnects += 1 }
}
