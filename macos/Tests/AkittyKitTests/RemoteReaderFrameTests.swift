import XCTest
@testable import AkittyKit

final class RemoteReaderFrameTests: XCTestCase {
    private func snapshot(wrapped: [Int]? = nil, padding: [Int] = [], alternate: Bool = false, cols: Int = 4, rows: Int = 2,
                          title: String = "title", lines: [String]? = nil,
                          partial: Bool = false, dirty: [Int]? = nil) throws -> Snapshot {
        let lineTexts = lines ?? Array(repeating: String(repeating: " ", count: cols), count: rows)
        let wrappedField = wrapped.map {
            ",\"wrapped\": [\($0.map(String.init).joined(separator: ","))]"
        } ?? ""
        let partialField = partial
            ? ",\"partial\": true, \"dirty\": [\((dirty ?? []).map(String.init).joined(separator: ","))]"
            : ""
        let json = """
        {
          "changed": true,
          "revision": 1,
          "cols": \(cols),
          "rows": \(rows),
          "title": "\(title)"\(wrappedField)\(partialField),
          "wrap_padding": [\(padding.map(String.init).joined(separator: ","))],
          "cells": [],
          "lines": [\(lineTexts.map { "\"\($0)\"" }.joined(separator: ", "))],
          "cursor": {"row": 0, "col": 0, "visible": true},
          "bracketed_paste": false,
          "app_cursor": false,
          "mouse_mode": false,
          "mouse_sgr": false,
          "mouse_drag": false,
          "mouse_motion": false,
          "focus_reporting": false,
          "alternate": \(alternate),
          "offset": 0,
          "history": 0,
          "clipboard": [],
          "exited": false
        }
        """
        return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    }

    private func frameObject(_ snapshot: Snapshot, seq: Int = 1) throws -> [String: Any] {
        let data = RemoteScreen.frame(snapshot, seq: seq, appearance: .standard)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func intValue(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    private func intArray(_ value: Any?) -> [Int]? {
        (value as? [Any])?.compactMap { intValue($0) }
    }

    func testWideGlyphReservesItsSecondColumnOnThePhone() throws {
        let session = try TerminalSession(cols: 10, rows: 3, headless: true)
        defer { try? session.close() }
        _ = try session.call("feed", ["text": "界🙂x"])
        let snapshot = try XCTUnwrap(session.snapshot())
        let rows = RemoteScreen.encodedRows(snapshot, appearance: .standard)
        // The phone creates the continuation from the wide flag. Sending another
        // cell there overwrites it with a space and shifts the reader text.
        XCTAssertEqual(rows.cells[0].map(\.col), [0, 2, 4])
        XCTAssertEqual(rows.cells[0].map { $0.attrs & 16 }, [16, 16, 0])
    }

    func testFullFrameCarriesWrappedAndAlternateOnlyWhenSet() throws {
        let plain = try frameObject(try snapshot())
        XCTAssertNil(plain["wrapped"])
        XCTAssertNil(plain["alternate"])

        let flagged = try frameObject(try snapshot(wrapped: [0], alternate: true))
        XCTAssertEqual(intArray(flagged["wrapped"]), [0])
        XCTAssertEqual(flagged["alternate"] as? Bool, true)
    }

    func testPaddingOnlyChangeReachesPhoneAndTracksVisibleWrappedRows() throws {
        let before = RemoteScreen.encodedRows(try snapshot(wrapped: [0]), appearance: .standard)
        let padded = try snapshot(wrapped: [0], padding: [0, 1])
        let after = RemoteScreen.encodedRows(padded, appearance: .standard)
        XCTAssertFalse(RemoteScreen.isUnchanged(after, from: before))
        XCTAssertEqual(intArray(try frameObject(padded)["wrapPadding"]), [0])
        let cropped = try snapshot(wrapped: [9], padding: [9], rows: 520)
        XCTAssertEqual(RemoteScreen.encodedRows(cropped, appearance: .standard).wrapPadding, [1])
    }

    func testOlderSnapshotWithoutWrappedDecodesAndEncodesEmpty() throws {
        let older = try snapshot()
        XCTAssertNil(older.wrapped)
        XCTAssertEqual(RemoteScreen.encodedRows(older, appearance: .standard).wrapped, [])
        XCTAssertNil(try frameObject(older)["wrapped"])

        let empty = try snapshot(wrapped: [])
        XCTAssertEqual(empty.wrapped, [])
        XCTAssertNil(try frameObject(empty)["wrapped"], "an empty list is omitted")
    }

    func testDeltaFramesCarryWrappedAndAlternate() throws {
        let baseSnapshot = try snapshot(lines: ["A   ", "B   "])
        let nextSnapshot = try snapshot(wrapped: [0], alternate: true, lines: ["A   ", "B   "])
        let base = RemoteScreen.encodedRows(baseSnapshot, appearance: .standard)
        let next = RemoteScreen.encodedRows(nextSnapshot, appearance: .standard)
        let delta = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(next, seq: 2, base: base, baseSeq: 1)) as? [String: Any])
        XCTAssertEqual(intValue(delta["base"]), 1, "these facts do not force a full frame")
        XCTAssertEqual(intArray(delta["wrapped"]), [0])
        XCTAssertEqual(delta["alternate"] as? Bool, true)

        let clearedSnapshot = try snapshot(lines: ["A   ", "B   "])
        let cleared = RemoteScreen.encodedRows(clearedSnapshot, appearance: .standard)
        let clearedDelta = try XCTUnwrap(JSONSerialization.jsonObject(
            with: RemoteScreen.frame(cleared, seq: 3, base: next, baseSeq: 2)) as? [String: Any])
        XCTAssertEqual(intValue(clearedDelta["base"]), 2)
        XCTAssertNil(clearedDelta["wrapped"])
        XCTAssertNil(clearedDelta["alternate"])
    }

    func testPreviewCarriesWrappedAndAlternate() throws {
        let data = RemoteScreen.preview(
            try snapshot(wrapped: [0], alternate: true, lines: ["A   ", "B   "]),
            appearance: .standard, pane: "1", version: 1, request: 1)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["status"] as? String, "ready")
        let screen = try XCTUnwrap(object["screen"] as? [String: Any])
        XCTAssertEqual(intArray(screen["wrapped"]), [0])
        XCTAssertEqual(screen["alternate"] as? Bool, true)
    }

    func testIsUnchangedComparesWrappedAndAlternate() throws {
        let base = RemoteScreen.encodedRows(try snapshot(), appearance: .standard)
        let wrapped = RemoteScreen.encodedRows(try snapshot(wrapped: [0]), appearance: .standard)
        let alternate = RemoteScreen.encodedRows(try snapshot(alternate: true), appearance: .standard)
        XCTAssertTrue(RemoteScreen.isUnchanged(base, from: base))
        XCTAssertFalse(RemoteScreen.isUnchanged(wrapped, from: base))
        XCTAssertFalse(RemoteScreen.isUnchanged(alternate, from: base))
        let same = RemoteScreen.encodedRows(
            try snapshot(wrapped: [0], alternate: true), appearance: .standard)
        let sameAgain = RemoteScreen.encodedRows(
            try snapshot(wrapped: [0], alternate: true), appearance: .standard)
        XCTAssertTrue(RemoteScreen.isUnchanged(sameAgain, from: same))
    }

    func testEncodedRowsShiftsSortsAndDeduplicatesWrapped() throws {
        let shifted = try snapshot(wrapped: [0, 9, 9, 519, 520], cols: 4, rows: 520)
        let rows = RemoteScreen.encodedRows(shifted, appearance: .standard)
        XCTAssertEqual(rows.rows, RemoteScreen.maxRows)
        XCTAssertEqual(rows.wrapped, [1, 511])
    }

    func testEncodedRowsDropsWrappedWhenColumnsAreCropped() throws {
        let wide = try snapshot(wrapped: [0], cols: 1500, rows: 2, lines: ["", ""])
        XCTAssertEqual(RemoteScreen.encodedRows(wide, appearance: .standard).wrapped, [])
    }

    func testWorkspaceFrameRejectsOutOfRangeWrapped() throws {
        XCTAssertNoThrow(try snapshot(wrapped: [1], cols: 4, rows: 2).validateWorkspaceFrame())
        XCTAssertThrowsError(try snapshot(wrapped: [2], cols: 4, rows: 2).validateWorkspaceFrame())
        XCTAssertThrowsError(try snapshot(wrapped: [-1], cols: 4, rows: 2).validateWorkspaceFrame())
    }

    func testApplyingPartialKeepsPartialWrapped() throws {
        let base = try snapshot(wrapped: [1])
        let partial = try snapshot(wrapped: [0], lines: ["B   "], partial: true, dirty: [1])
        let applied = try XCTUnwrap(base.applying(partial))
        XCTAssertEqual(applied.wrapped, [0])
    }
}
