import AppKit
import XCTest
@testable import AkittyKit

final class RequestArchiveTests: XCTestCase {
    private func directory() -> URL {
        let root = URL(fileURLWithPath: "/tmp/akitty-summaries-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func open(_ store: AgentEventStore) -> RequestArchive {
        let archive = RequestArchive(store: store)
        archive.start(); archive.flush()
        return archive
    }

    private func record(_ id: String, state: String = "denied") -> AgentRequests.RequestRecord {
        var record = AgentRequests.RequestRecord(id: id, pane: "private-pane", paneSession: 7123456789,
                                                 enqueued: 5, deadline: 10, workspaceName: "private-workspace", state: state)
        record.errorMessage = "private-command"
        record.workspaceInstance = "private-identity"
        record.approval = "human"; record.approvalDecision = "denied"
        return record
    }

    func testOffCreatesNothingAndEnablingAdmitsOnlyNewFinishedSummaries() throws {
        let root = directory()
        let store = AgentEventStore(directory: root, segmentLimit: 4096)
        let archive = open(store)
        let previous = record("before", state: "outcome_unknown")
        archive.record(previous); archive.flush()
        XCTAssertEqual(archive.status, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        archive.setSaving(true); archive.flush()
        archive.record(previous, updateOnly: true)
        archive.record(record("invalid ID"))
        archive.record(record("busy", state: "queued"))
        archive.record(record("live", state: "awaiting_approval"))
        archive.record(record("new"))
        archive.flush()
        let file = root.appendingPathComponent("request-summaries.json")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("private-"))
        XCTAssertFalse(text.contains("7123456789"))
        XCTAssertEqual(open(store).saved.map(\.id), ["new"])
        XCTAssertTrue(try store.export().isEmpty)
    }

    func testBoundedSnapshotKeepsNewestCompletionsAndUpdatesReceiptsInPlace() throws {
        let root = directory()
        do {
            let store = AgentEventStore(directory: root, segmentLimit: 4096)
            let archive = open(store)
            archive.setSaving(true); archive.flush()
            let old = record("old", state: "outcome_unknown")
            archive.record(old)
            var retained = record("same-id", state: "outcome_unknown")
            archive.record(retained)
            for n in 1..<RequestArchive.limit { archive.record(record(String(repeating: "a", count: 60) + String(n))) }
            archive.record(old, updateOnly: true)
            retained.observedWorkspaceReceipt = true
            archive.record(retained, updateOnly: true)
            archive.flush()
            XCTAssertEqual(archive.status, .on)
            let data = try XCTUnwrap(store.readRequestSummaries())
            XCTAssertLessThanOrEqual(data.count, RequestArchive.byteLimit)
            XCTAssertGreaterThan(data.count, store.segmentLimit)
        }
        let restored = open(AgentEventStore(directory: root))
        XCTAssertEqual(restored.saved.count, RequestArchive.limit)
        let first = try XCTUnwrap(restored.saved.first)
        XCTAssertEqual(first.id, "same-id")
        let row = AgentRequestHistoryRow(first)
        XCTAssertEqual(row.phase, .receipt)
        XCTAssertTrue(row.initiallyUnknown && row.archived)
        XCTAssertFalse(row.pending || row.canShow || row.canCheck)
        XCTAssertFalse(restored.saved.contains { $0.id == "old" })
    }

    func testCompletionsAfterConsentIncludeTheFirstAsynchronousWrite() throws {
        let store = AgentEventStore(directory: directory())
        let archive = open(store)
        archive.setSaving(true)
        archive.record(record("just-confirmed"))
        archive.flush()
        XCTAssertEqual(open(store).saved.map(\.id), ["just-confirmed"])
    }

    func testQueuedWritesNeverRecreateADeletedSnapshotAndEventsAreIndependent() throws {
        let store = AgentEventStore(directory: directory())
        try store.append(event: "original", session: "test", provenance: "host")
        let events = try store.export()
        let archive = open(store)
        for n in 0..<5 {
            archive.setSaving(true); archive.flush()
            let previous = record("old-\(n)")
            for i in 0..<64 { archive.record(record("request-\(i)")) }
            archive.record(previous)
            archive.setSaving(false)
            archive.record(previous, updateOnly: true)
            archive.flush()
            XCTAssertEqual(archive.status, .off)
            XCTAssertTrue(archive.saved.isEmpty)
            XCTAssertNil(try store.readRequestSummaries())
            XCTAssertEqual(open(store).status, .off)
            XCTAssertEqual(try store.export(), events)
        }
    }

    func testAnotherWriterCannotDeleteOrOverwriteTheOwnersSummaries() throws {
        let root = directory()
        let owner = open(AgentEventStore(directory: root))
        let observer = open(AgentEventStore(directory: root))
        owner.setSaving(true); owner.flush()
        owner.record(record("original")); owner.flush()
        observer.setSaving(true); observer.flush()
        guard case .failed = observer.status else { return XCTFail("second writer was accepted") }
        observer.setSaving(false); observer.flush()
        guard case .failed = observer.status else { return XCTFail("second writer deleted history") }
        owner.record(record("next")); owner.flush()
        XCTAssertEqual(owner.status, .on)
        XCTAssertEqual(owner.saved.map(\.id), ["original", "next"])
    }

    func testInvalidOrInterruptedFileIsNeverInterpretedAsAnEmptyEnabledArchive() throws {
        let root = directory()
        let store = AgentEventStore(directory: root)
        let archive = open(store)
        archive.setSaving(true); archive.flush()
        archive.record(record("job")); archive.flush()
        let valid = try XCTUnwrap(store.readRequestSummaries())
        let file = root.appendingPathComponent("request-summaries.json")
        let pending = root.appendingPathComponent("request-summaries.pending")
        try FileManager.default.copyItem(at: file, to: pending)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        var invalid = entries[0]
        invalid["id"] = "invalid\nid"
        for value in [["version": 2, "entries": entries], ["version": 1, "entries": entries + entries],
                      ["version": 1, "entries": [invalid]]] as [[String: Any]] {
            try JSONSerialization.data(withJSONObject: value).write(to: file)
            let reopened = open(store)
            guard case .failed = reopened.status else { return XCTFail("unexpected saved format was accepted") }
            XCTAssertTrue(reopened.saved.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        }
        try Data(repeating: 0, count: RequestArchive.byteLimit + 1).write(to: file)
        let oversized = open(store)
        guard case .failed = oversized.status else { return XCTFail("oversized archive read") }
        oversized.setSaving(false); oversized.flush()
        XCTAssertEqual(oversized.status, .off)
        XCTAssertNil(try store.readRequestSummaries())
    }

    func testLostStorageDoesNotReenableSavingOrFollowLinks() throws {
        let root = directory()
        let store = AgentEventStore(directory: root)
        let archive = open(store)
        archive.setSaving(true); archive.flush()
        let file = root.appendingPathComponent("request-summaries.json")
        try FileManager.default.removeItem(at: file)
        archive.record(record("after-removal")); archive.flush()
        guard case .failed = archive.status else { return XCTFail("archive was recreated") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let target = root.appendingPathComponent("independent")
        try Data("preserved".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let linked = open(store)
        guard case .failed = linked.status else { return XCTFail("link was followed") }
        linked.setSaving(false); linked.flush()
        guard case .failed = linked.status else { return XCTFail("unexpected deletion") }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "preserved")
    }

    @MainActor func testConfirmedDeletionSurvivesAWriteFailureWhileSheetIsOpen() async throws {
        _ = NSApplication.shared
        let root = directory()
        let store = AgentEventStore(directory: root)
        let service = AgentRequests(source: { [] }, store: store)
        let history = AgentRequestHistoryController(service: service)
        defer { history.close(); service.stop() }
        let archive = service.archive
        archive.flush(); archive.setSaving(true); archive.flush()
        archive.record(record("saved")); archive.flush()
        history.showWindow(nil)
        let window = try XCTUnwrap(history.window)
        let file = root.appendingPathComponent("request-summaries.json")
        func interruptWrite() throws {
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
            archive.record(record("missed")); archive.flush()
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            guard case .failed = archive.status else { return XCTFail("history write did not fail") }
            history.refresh()
            XCTAssertFalse(history.reloadButton.isHidden)
            XCTAssertTrue(history.retention.stringValue.contains("paused"))
        }
        try interruptWrite()
        history.reloadSummaries(nil)
        archive.flush(); history.refresh()
        XCTAssertEqual(history.rows.map(\.key.id), ["saved"])
        XCTAssertTrue(history.reloadButton.isHidden)
        history.changeSaving(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        try interruptWrite()
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        let deadline = Date().addingTimeInterval(3)
        while archive.status != .off, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        history.refresh()
        XCTAssertEqual(archive.status, .off)
        XCTAssertTrue(history.rows.isEmpty)
        XCTAssertNil(try store.readRequestSummaries())
    }
}
