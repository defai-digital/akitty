import Foundation
import XCTest
@testable import AkittyKit

@MainActor final class WorkspaceUpdateRecoveryTests: XCTestCase {
    private func relay() throws -> (WorkspaceConnection, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("updates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("relay")
        let calls = root.appendingPathComponent("calls")
        // The first two subscribers drop. The third stays blocked until
        // cancellation. All connections share a log of operation names.
        let body = #"""
        #!/usr/bin/env python3
        import json, os, sys, time
        path = os.environ["TEST_CALLS"]
        stream = sys.stdin.buffer
        while header := stream.read(4):
            request = json.loads(stream.read(int.from_bytes(header, "big")))
            op = request["op"]
            with open(path, "a") as log:
                print(op, file=log)
            if op == "wait_update":
                with open(path) as log:
                    count = log.read().splitlines().count("subscribe_updates")
                time.sleep(0.10 if count < 3 else 8)
                break
            value = {"hello": {"protocol": 1, "output_updates": True},
                     "prepare_pane_updates": {"key": "0"*64}}.get(op, {})
            data = json.dumps({"version":1, "ok":True, "data":value}).encode()
            sys.stdout.buffer.write(len(data).to_bytes(4, "big") + data)
            sys.stdout.buffer.flush()
        """#
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var environment = ProcessInfo.processInfo.environment
        environment["TEST_CALLS"] = calls.path
        return (try WorkspaceConnection(host: nil, helper: script, environment: environment), calls)
    }

    func testCancelledWatcherCannotStartOrSendHelloOnTheSharedWriter() async throws {
        let (data, calls) = try relay()
        defer { data.disconnect() }
        let updates = WorkspaceUpdates(workspaceName: "demo", data: data, pane: 1)
        updates.cancel()
        updates.start { _ in XCTFail("Delivered updates after cancellation") }
        try await Task.sleep(for: .milliseconds(150))
        _ = try await Task.detached { try data.payload(["op": "list"]) }.value
        XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), "list\n")
    }

    func testReleasingAnUnusedSourceLeavesTheWriterAlive() throws {
        let (data, _) = try relay()
        defer { data.disconnect() }
        _ = WorkspaceUpdates(workspaceName: "demo", data: data)
        WorkspaceUpdates(workspaceName: "demo", data: data).cancel()
        XCTAssertTrue(data.isConnected)
    }

    func testWakeRestoresAParkedWatcherOnceWithoutReopeningTheWriter() async throws {
        let (data, calls) = try relay()
        defer { data.disconnect() }
        let updates = WorkspaceUpdates(workspaceName: "demo", data: data, pane: 1)
        defer { updates.cancel() }
        var active = false
        updates.start { active = $0 }
        func operations() -> [String] {
            (try? String(contentsOf: calls, encoding: .utf8).components(separatedBy: "\n")) ?? []
        }
        func subscriptions() -> Int { operations().filter { $0 == "subscribe_updates" }.count }
        for _ in 0..<400 where subscriptions() < 2 || active { try await Task.sleep(for: .milliseconds(10)) }
        // Give both the simulated disconnect and any automatic retry time to arrive.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(subscriptions(), 2)
        XCTAssertFalse(active)
        updates.resumeAfterWake()
        updates.resumeAfterWake()
        for _ in 0..<200 where !active { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(active)
        updates.resumeAfterWake()
        updates.cancel()
        updates.resumeAfterWake()
        _ = try await Task.detached { try data.payload(["op": "list"]) }.value
        XCTAssertTrue(data.isConnected)
        XCTAssertEqual(subscriptions(), 3)
        XCTAssertEqual(operations().filter { $0 == "hello" }.count, 1)
        XCTAssertEqual(operations().filter { $0 == "prepare_pane_updates" }.count, 3)
        XCTAssertTrue(Set(operations()).subtracting(["", "hello", "prepare_pane_updates", "subscribe_updates",
                                                     "wait_update", "list"]).isEmpty)
    }
}
