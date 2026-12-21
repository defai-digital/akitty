import Foundation
import XCTest
@testable import AkittyKit

final class SavedPaneLabelsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let retention: TimeInterval = 30 * 86_400

    private func makeKey(
        host: String? = "remote-a",
        name: String = "project-a",
        workspaceID: String = String(repeating: "f", count: 64),
        pane: UInt32 = 7
    ) -> SavedPaneLabels.Key {
        SavedPaneLabels.Key(host: host, name: name, workspaceID: workspaceID, pane: pane)
    }

    func testLabelRequiresExactHostNameWorkspaceAndPane() throws {
        var labels = SavedPaneLabels()
        let key = makeKey()
        try labels.set("API tests", for: key, now: now)

        XCTAssertEqual(labels.label(for: key, now: now), "API tests")
        XCTAssertNil(labels.label(for: makeKey(host: "remote-b"), now: now))
        XCTAssertNil(labels.label(for: makeKey(host: nil), now: now))
        XCTAssertNil(labels.label(for: makeKey(name: "project-b"), now: now))
        XCTAssertNil(labels.label(for: makeKey(workspaceID: String(repeating: "b", count: 64)), now: now))
        XCTAssertNil(labels.label(for: makeKey(pane: 8), now: now))
    }

    func testLabelExpiresAtExactRetentionBoundary() throws {
        var labels = SavedPaneLabels()
        let key = makeKey()
        let deadline = now.addingTimeInterval(retention)
        try labels.set("API tests", for: key, now: now)

        XCTAssertEqual(labels.label(for: key, now: deadline.addingTimeInterval(-1)), "API tests")
        XCTAssertNil(labels.label(for: key, now: deadline))
    }

    func testRemoveWorkspaceRemovesOnlyMatchingGroup() throws {
        var labels = SavedPaneLabels()
        let original = makeKey(pane: 7)
        let siblingPane = makeKey(pane: 8)
        let otherHost = makeKey(host: "remote-b", pane: 7)
        let localHost = makeKey(host: nil, pane: 7)
        let otherName = makeKey(name: "project-b", pane: 7)
        let otherID = makeKey(workspaceID: String(repeating: "b", count: 64), pane: 7)
        let keys = [original, siblingPane, otherHost, localHost, otherName, otherID]

        for (index, key) in keys.enumerated() {
            try labels.set("Label \(index)", for: key, now: now)
        }
        labels.removeWorkspace(original)

        XCTAssertNil(labels.label(for: original, now: now))
        XCTAssertNil(labels.label(for: siblingPane, now: now))
        XCTAssertEqual(labels.label(for: otherHost, now: now), "Label 2")
        XCTAssertEqual(labels.label(for: localHost, now: now), "Label 3")
        XCTAssertEqual(labels.label(for: otherName, now: now), "Label 4")
        XCTAssertEqual(labels.label(for: otherID, now: now), "Label 5")
        XCTAssertEqual(labels.count, 4)
    }

    func testEncodedJSONOmitsRawWorkspaceMetadata() throws {
        var labels = SavedPaneLabels()
        let key = makeKey(
            host: "prod-host.example",
            name: "payments-ci",
            workspaceID: String(repeating: "2", count: 64),
            pane: 9
        )
        try labels.set("API tests", for: key, now: now)

        let data = try labels.encoded()
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("prod-host.example"))
        XCTAssertFalse(json.contains("payments-ci"))
        XCTAssertFalse(json.contains(String(repeating: "2", count: 64)))
        XCTAssertTrue(json.contains("API tests"))

        let decoded = try SavedPaneLabels.decode(data, now: now)
        XCTAssertEqual(decoded, labels)
        XCTAssertEqual(decoded.label(for: key, now: now), "API tests")
    }

    func testCapacityAllowsExistingUpdateAndReclaimsExpiredSlot() throws {
        var labels = SavedPaneLabels()
        let first = makeKey(pane: 1)
        try labels.set("First", for: first, now: now)
        for pane in 2...UInt32(WorkspacePaneLabels.limit) {
            try labels.set("Label \(pane)", for: makeKey(pane: pane), now: now.addingTimeInterval(1))
        }
        XCTAssertEqual(labels.count, WorkspacePaneLabels.limit)

        let fullNow = now.addingTimeInterval(2)
        let overflow = makeKey(pane: UInt32(WorkspacePaneLabels.limit + 1))
        XCTAssertThrowsError(try labels.set("Overflow", for: overflow, now: fullNow))
        XCTAssertEqual(labels.count, WorkspacePaneLabels.limit)

        let existing = makeKey(pane: 2)
        try labels.set("Updated", for: existing, now: fullNow)
        XCTAssertEqual(labels.count, WorkspacePaneLabels.limit)
        XCTAssertEqual(labels.label(for: existing, now: fullNow), "Updated")

        let firstExpiry = now.addingTimeInterval(retention)
        XCTAssertNil(labels.label(for: first, now: firstExpiry))
        XCTAssertEqual(labels.count, WorkspacePaneLabels.limit)

        try labels.set("Reclaimed", for: overflow, now: firstExpiry)
        XCTAssertEqual(labels.count, WorkspacePaneLabels.limit)
        XCTAssertEqual(labels.label(for: overflow, now: firstExpiry), "Reclaimed")
        XCTAssertNil(labels.label(for: first, now: firstExpiry))
    }

    func testSavedTextAndAddressAreRevalidatedOnRestore() throws {
        var labels = SavedPaneLabels()
        let value = String(repeating: "🧪", count: 24)
        try labels.set(" \(value)  ", for: makeKey(), now: now)
        let encoded = try labels.encoded()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let entry = try XCTUnwrap((json["entries"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["label"] as? String, value)
        func reject(_ entries: [[String: Any]], version: Int = 1, file: StaticString = #filePath, line: UInt = #line) throws {
            let data = try JSONSerialization.data(withJSONObject: ["version": version, "entries": entries])
            XCTAssertThrowsError(try SavedPaneLabels.decode(data, now: now), file: file, line: line)
        }
        try reject([entry], version: 2)
        try reject([entry, entry])
        for invalid in ["", " foo", "ok\nno", "[other]", "hidden\u{202e}", value + "a"] {
            var altered = entry
            altered["label"] = invalid
            try reject([altered])
        }
        var address = try XCTUnwrap(entry["address"] as? [String: Any])
        var altered = entry
        address["pane"] = 0
        altered["address"] = address
        try reject([altered])
        XCTAssertEqual(try SavedPaneLabels.decode(encoded, now: now.addingTimeInterval(-300)), labels)
        XCTAssertThrowsError(try SavedPaneLabels.decode(encoded, now: now.addingTimeInterval(-301)))
        var tooBig = encoded
        tooBig.append(Data(repeating: 32, count: SavedPaneLabels.byteLimit))
        XCTAssertThrowsError(try SavedPaneLabels.decode(tooBig, now: now))
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    @MainActor private func commit(_ change: PaneLabelStorage.Change, in store: PaneLabelStorage) async throws -> SavedPaneLabels {
        try await withCheckedThrowingContinuation { continuation in
            store.apply(change) { continuation.resume(with: $0) }
        }
    }

    @MainActor func testLoadCreatesNothingAndSavedLabelsAreIndependentOfHistory() async throws {
        let root = directory()
        let url = root.appendingPathComponent("pane-labels")
        let file = url.appendingPathComponent("pane-labels.json")
        let key = makeKey()
        let store = PaneLabelStorage(directory: url)
        let empty = try await commit(.load, in: store)
        XCTAssertEqual(empty.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let events = AgentEventStore(directory: root.appendingPathComponent("agent-events"))
        try events.append(event: "first", session: "123", provenance: "host")
        try events.writeRequestSummaries(Data("summary".utf8), creating: true)
        let saved = try await commit(.set(key, "Compilers"), in: store)
        XCTAssertEqual(saved.label(for: key), "Compilers")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(permissions[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o700)
        let second = PaneLabelStorage(directory: url)
        do { _ = try await commit(.load, in: second); XCTFail("Two writers") } catch {}
        XCTAssertNotNil(second.warning)
        XCTAssertEqual(try Data(contentsOf: file), try saved.encoded())
        XCTAssertFalse(String(decoding: try events.export(), as: UTF8.self).contains("Compilers"))
        _ = try await commit(.clear, in: store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try events.readRequestSummaries(), Data("summary".utf8))
    }

    @MainActor func testPendingSnapshotIsDiscardedAndCorruptionCanBeCleared() async throws {
        let url = directory()
        let file = url.appendingPathComponent("pane-labels.json")
        let pending = url.appendingPathComponent("pane-labels.pending")
        let store = PaneLabelStorage(directory: url)
        let saved = try await commit(.set(makeKey(), "Verified"), in: store)
        XCTAssertTrue(FileManager.default.createFile(atPath: pending.path, contents: Data("incomplete".utf8),
                                                    attributes: [.posixPermissions: 0o600]))
        let read = try await commit(.load, in: store)
        XCTAssertEqual(read, saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        for invalid in [Data("incomplete".utf8), Data(repeating: 65, count: SavedPaneLabels.byteLimit + 1)] {
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: invalid,
                                                        attributes: [.posixPermissions: 0o600]))
            do { _ = try await commit(.load, in: store); XCTFail("Invalid saved labels accepted") } catch {}
            XCTAssertNotNil(store.warning)
            _ = try await commit(.clear, in: store)
            XCTAssertNil(store.warning)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @MainActor func testRefusedUpdatePreservesPreviousSnapshotAndOtherFiles() async throws {
        let url = directory()
        let file = url.appendingPathComponent("pane-labels.json")
        let pending = url.appendingPathComponent("pane-labels.pending")
        let store = PaneLabelStorage(directory: url)
        let saved = try await commit(.set(makeKey(), "First"), in: store)
        try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: file)
        do { _ = try await commit(.set(makeKey(), "Second"), in: store); XCTFail("Unsafe pending file") } catch {}
        XCTAssertNotNil(store.warning)
        XCTAssertEqual(try Data(contentsOf: file), try saved.encoded())
        try FileManager.default.removeItem(at: pending)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        do { _ = try await commit(.load, in: store); XCTFail("Wrong mode") } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let restored = try await commit(.load, in: store)
        XCTAssertNil(store.warning)
        XCTAssertEqual(restored, saved)
    }
}
