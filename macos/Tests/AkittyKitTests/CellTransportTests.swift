import XCTest
@testable import AkittyKit

/// The negotiated binary cell block must decode to exactly the same `Snapshot` as the JSON cells,
/// and a damaged block must fail cleanly so the caller can fall back.
final class CellTransportTests: XCTestCase {
    func testSparseAndScrolledMergesMatchFullSnapshotsAfterEveryUpdate() throws {
        for binary in [false, true] {
            let session = try TerminalSession(cols: 24, rows: 8, headless: true)
            defer { try? session.close() }
            _ = try session.call("feed", ["text": (0..<8).map { "\u{1b}[\($0 + 1);1Hrow \($0) 界 e\u{301}" }.joined()])
            var held = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: binary))
            for step in 0..<60 {
                let text: String
                switch step % 5 {
                case 0: text = "\u{1b}]2;metadata \(step)\u{7}"
                case 1: text = "\u{1b}[2;1H\u{1b}[2K\u{1b}[7;1H\u{1b}[31mchanged \(step)\u{1b}[0m"
                case 2: text = "\u{1b}[8;1H\r\nscroll \(step)"
                case 3: text = "\u{1b}[1;1H界 e\u{301}\u{1b}[4;1H\u{1b}[2K"
                default: text = "\u{1b}[3;1H\u{1b}[2K\u{1b}[8;1Htail \(step)"
                }
                _ = try session.call("feed", ["text": text])
                held = try XCTUnwrap(try session.snapshot(since: held.revision, base: held, binary: binary))
                let full = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: binary))
                XCTAssertEqual(fingerprint(held), fingerprint(full), "step \(step), binary \(binary)")
                XCTAssertEqual(held.lines, full.lines)
                for row in 0..<held.rows {
                    let slice = held.cells(in: row)
                    XCTAssertEqual(slice.map(\.col), full.cells.filter { $0.row == row }.map(\.col))
                    XCTAssertTrue(slice.allSatisfy { $0.row == row })
                }
                let chosen: Set<Int> = [0, 2, 6]
                let selected = held.cells(in: chosen)
                var selectedSnapshot = held
                selectedSnapshot.cells = selected
                var expectedSnapshot = held
                expectedSnapshot.cells = held.cells.filter { chosen.contains($0.row) }
                XCTAssertEqual(fingerprint(selectedSnapshot), fingerprint(expectedSnapshot))
            }
        }
    }

    private func fingerprint(_ snapshot: Snapshot) -> [String] {
        snapshot.cells.map { cell in
            [String(cell.row), String(cell.col), cell.text, String(describing: cell.fg), String(describing: cell.bg),
             "\(cell.bold)\(cell.italic)\(cell.underline)\(cell.selected)\(cell.search)\(cell.activeSearch)\(cell.wide)",
             String(describing: cell.ustyle), String(describing: cell.ucolor),
             String(describing: cell.strike), String(describing: cell.link)].joined(separator: "|")
        }
    }

    private func assertSameSnapshot(_ a: Snapshot, _ b: Snapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fingerprint(a), fingerprint(b), "cells differ", file: file, line: line)
        XCTAssertEqual(a.revision, b.revision, file: file, line: line)
        XCTAssertEqual(a.cols, b.cols, file: file, line: line)
        XCTAssertEqual(a.rows, b.rows, file: file, line: line)
        XCTAssertEqual(a.lines, b.lines, file: file, line: line)
        XCTAssertEqual(a.partial, b.partial, file: file, line: line)
        XCTAssertEqual(a.dirty, b.dirty, file: file, line: line)
        XCTAssertEqual(a.shift, b.shift, file: file, line: line)
        XCTAssertEqual(a.links, b.links, file: file, line: line)
        XCTAssertEqual(a.cursor.row, b.cursor.row, file: file, line: line)
        XCTAssertEqual(a.cursor.col, b.cursor.col, file: file, line: line)
    }

    private func feedShowcase(_ session: TerminalSession) throws {
        _ = try session.call("feed", ["text": "\u{1b}[2J\u{1b}[H"
            + "\u{1b}[31mred \u{1b}[4m\u{1b}[58;2;200;10;10munder\u{1b}[0m "
            + "\u{1b}]8;;https://example.test/a\u{1b}\\link\u{1b}]8;;\u{1b}\\ "
            + "界 wide e\u{301}combining\r\n"
            + "\u{1b}[38;2;10;200;30m\u{1b}[48;2;1;2;3mRGB\u{1b}[0m\r\n"
            + "boring last line"])
        // Selection and a find hit exercise the attrs bits beyond colour/width.
        _ = try session.call("select", ["start_row": 0, "start_col": 0, "end_row": 0, "end_col": 5])
        _ = try session.call("find", ["text": "link"])
    }

    func testScrolledBinaryCellsKeepStylesLinksAndGraphemes() throws {
        let session = try TerminalSession(cols: 24, rows: 5, headless: true, scrollback: 2)
        defer { try? session.close() }
        func line(_ n: Int) -> String {
            "\(n) \u{1b}[4;58:2::3:10:99m界e\u{301}\u{1b}[0m "
                + "\u{1b}]8;;https://example.test/x\u{7}link\u{1b}]8;;\u{7}"
        }
        _ = try session.call("feed", ["text": (0..<7).map(line).joined(separator: "\r\n")])
        let first = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: true))
        _ = try session.call("feed", ["text": "\r\n" + line(7)])
        let merged = try XCTUnwrap(try session.snapshot(since: first.revision, base: first, binary: true))
        XCTAssertEqual(merged.shift, 1)
        XCTAssertEqual(merged.dirty, [4])
        let full = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: false))
        XCTAssertEqual(fingerprint(merged), fingerprint(full))
        XCTAssertEqual(merged.lines, full.lines)
        for row in [0, 4] {
            let cells = merged.cells(in: row)
            XCTAssertTrue(cells.contains { $0.wide && $0.text == "界" && $0.ucolor == [3, 10, 99] })
            XCTAssertTrue(cells.contains { $0.text.isEmpty })
            XCTAssertTrue(cells.contains { $0.text.unicodeScalars.count == 2 })
            let linked = try XCTUnwrap(cells.first { $0.link != nil })
            XCTAssertEqual(merged.hyperlink(row: row, col: linked.col)?.absoluteString, "https://example.test/x")
        }
    }

    func testBinaryReplySlicesOutliveTheirOwner() throws {
        let session = try TerminalSession(cols: 20, rows: 4, headless: true)
        defer { try? session.close() }
        _ = try session.call("feed", ["text": "A"])
        var data: Data? = try CoreBridge.raw(["op": "snapshot", "id": session.id, "compact": true, "cells": "binary"])
        let separator = try XCTUnwrap(data!.firstIndex(of: 0))
        let head = data![..<separator], block = data![data!.index(after: separator)...]
        data = nil
        let reply = try XCTUnwrap((try? JSONSerialization.jsonObject(with: head)) as? [String: Any])
        let payload = try XCTUnwrap(reply["data"] as? [String: Any])
        let meta = try XCTUnwrap(payload["cells_binary"] as? [String: Any])
        let count = try XCTUnwrap(meta["count"] as? Int)
        let cells = try CellBlock.decode(block, count: count)
        XCTAssertEqual(cells.map(\.text), ["A"])
    }

    /// One-shot events travel in the JSON head of a binary reply and must reach the caller exactly once, including on
    /// a cell at the engine's combining-mark cap (the longest cell text the block has to carry).
    func testBinarySnapshotDeliversOneShotBellOnce() throws {
        let session = try TerminalSession(cols: 20, rows: 4, headless: true)
        defer { try? session.close() }
        _ = try session.call("feed", ["text": "a" + String(repeating: "\u{301}", count: 40) + " ok\u{7}"])
        let first = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: true))
        XCTAssertNotNil(first.cells_binary)
        XCTAssertEqual(first.bell, true)
        XCTAssertTrue(first.cells.contains { $0.text.unicodeScalars.count > 1 })
        _ = try session.call("feed", ["text": "!"])
        let next = try XCTUnwrap(try session.snapshot(since: first.revision, base: first, binary: true))
        XCTAssertNotEqual(next.bell, true, "a bell is delivered once")
    }

    /// A partial reply the host cannot apply (its base is gone) already took the bell and clipboard
    /// entries from the core, so the full resync that replaces it must still deliver them.
    func testPartialResyncKeepsOneShotEvents() throws {
        for binary in [true, false] {
            let session = try TerminalSession(cols: 20, rows: 4, headless: true)
            defer { try? session.close() }
            _ = try session.call("feed", ["text": "first"])
            let first = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: binary))
            _ = try session.call("feed", ["text": "\r\nsecond\u{7}\u{1b}]52;c;aGk=\u{7}"])
            // No base: the partial cannot be applied and resyncs.
            let resynced = try XCTUnwrap(try session.snapshot(since: first.revision, base: nil, binary: binary))
            XCTAssertNotEqual(resynced.partial, true)
            XCTAssertEqual(resynced.bell, true, "binary=\(binary)")
            XCTAssertEqual(resynced.clipboard, ["hi"], "binary=\(binary)")
            XCTAssertTrue(resynced.text.contains("second"))
            let after = try XCTUnwrap(try session.snapshot(since: nil, base: nil, binary: binary))
            XCTAssertNotEqual(after.bell, true, "delivered once")
            XCTAssertEqual(after.clipboard, [])
        }
    }

    /// A replacement request that fails must not lose the events its reply already took; the next
    /// snapshot delivers them, even when the pane is otherwise idle.
    func testEventsFromAFailedResyncReachTheNextSnapshot() throws {
        let session = try TerminalSession(cols: 20, rows: 4, headless: true)
        defer { try? session.close() }
        let first = try XCTUnwrap(try session.snapshot())
        XCTAssertThrowsError(try session.replacing(bell: true, clipboard: ["older"]) { throw AkittyError.core("resync failed") })
        XCTAssertThrowsError(try session.replacing(bell: nil, clipboard: ["oldest"]) { throw AkittyError.core("outer failed") })
        let next = try XCTUnwrap(try session.snapshot(since: first.revision, base: first), "an idle pane still delivers held events")
        XCTAssertEqual(next.bell, true)
        XCTAssertEqual(next.clipboard, ["oldest", "older"])
        XCTAssertNil(try session.snapshot(since: next.revision, base: next), "held events are delivered once")
    }

    func testUndecodableBinaryHeadEventsAreRecovered() {
        let head = Data(#"{"version":1,"ok":true,"data":{"bell":true,"clipboard":["a","b"]}}"#.utf8)
        let events = TerminalSession.oneShotEvents(head: head)
        XCTAssertEqual(events.bell, true); XCTAssertEqual(events.clipboard, ["a", "b"])
        XCTAssertNil(TerminalSession.oneShotEvents(head: Data("not json".utf8)).bell)
    }

    func testBinaryAndJSONSnapshotsAgree() throws {
        let jsonSession = try TerminalSession(cols: 40, rows: 8, headless: true)
        let binarySession = try TerminalSession(cols: 40, rows: 8, headless: true)
        defer { try? jsonSession.close(); try? binarySession.close() }
        for session in [jsonSession, binarySession] { try feedShowcase(session) }
        let jsonFull = try XCTUnwrap(try jsonSession.snapshot(since: nil, base: nil, binary: false))
        let binaryFull = try XCTUnwrap(try binarySession.snapshot(since: nil, base: nil, binary: true))
        assertSameSnapshot(jsonFull, binaryFull)
        // Scroll both identically: partial + shift replies must agree too.
        for session in [jsonSession, binarySession] {
            _ = try session.call("feed", ["text": "\u{1b}[8;1H\r\none\r\ntwo\r\nthree"])
        }
        let jsonPartial = try XCTUnwrap(try jsonSession.snapshot(since: jsonFull.revision, base: jsonFull, binary: false))
        let binaryPartial = try XCTUnwrap(try binarySession.snapshot(since: binaryFull.revision, base: binaryFull, binary: true))
        XCTAssertEqual(jsonPartial.partial, true)
        XCTAssertNotNil(jsonPartial.shift)
        assertSameSnapshot(jsonPartial, binaryPartial)
    }

    func testBinaryBlockPreservesTextAndIndependentColourRuns() throws {
        let white: [UInt8] = [255, 255, 255], black: [UInt8] = [0, 0, 0], blue: [UInt8] = [1, 2, 255]
        let foregrounds = [white, white, blue, blue, black, white, white]
        let backgrounds = [black, black, black, white, white, blue, black]
        let texts = ["A", "", "é", "界", "🍀", "e\u{301}", "\u{0}"]
        var block = Data()
        for i in texts.indices {
            block.append(contentsOf: [0, 0, 0, 0, UInt8(i), 0])
            block.append(contentsOf: foregrounds[i])
            block.append(contentsOf: backgrounds[i])
            block.append(contentsOf: [4, 1, 1]) // Single underline, with its own colour.
            block.append(contentsOf: blue)
            block.append(UInt8(texts[i].utf8.count))
            block.append(contentsOf: texts[i].utf8)
        }
        let cells = try CellBlock.decode(block, count: texts.count)
        XCTAssertEqual(cells.map { Array($0.fg) }, foregrounds)
        XCTAssertEqual(cells.map { Array($0.bg) }, backgrounds)
        XCTAssertTrue(cells.allSatisfy { $0.ucolor.map { Array($0) } == blue })
        XCTAssertEqual(cells.map { Array($0.text.utf8) }, texts.map { Array($0.utf8) })
    }

    func testBinaryBlockRejectsInvalidUTF8() {
        for bytes in [[0x80], [0xff], [0xc2], [0xc0, 0x80], [0xe2, 0x82], [0xed, 0xa0, 0x80]] as [[UInt8]] {
            var block = Data(repeating: 0, count: 15)
            block.append(UInt8(bytes.count))
            block.append(contentsOf: bytes)
            XCTAssertThrowsError(try CellBlock.decode(block, count: 1), "\(bytes)")
        }
    }

    func testBinaryBlockRejectsTruncatedAndCorruptData() throws {
        let session = try TerminalSession(cols: 20, rows: 4, headless: true)
        defer { try? session.close() }
        _ = try session.call("feed", ["text": "\u{1b}[31mhello world"])
        let data = try CoreBridge.raw(["op": "snapshot", "id": session.id, "compact": true, "cells": "binary"])
        let separator = try XCTUnwrap(data.firstIndex(of: 0), "binary reply must carry a NUL separator")
        let head = try JSONSerialization.jsonObject(with: data[..<separator]) as? [String: Any]
        let meta = (head?["data"] as? [String: Any])?["cells_binary"] as? [String: Any]
        let count = try XCTUnwrap(meta?["count"] as? Int)
        let block = data[data.index(after: separator)...]
        XCTAssertEqual(block.count, meta?["bytes"] as? Int)
        XCTAssertEqual(try CellBlock.decode(block, count: count).count, count)
        // A blank screen has no cells; an empty block must decode to no cells, not throw.
        XCTAssertEqual(try CellBlock.decode(Data(), count: 0).count, 0)
        XCTAssertThrowsError(try CellBlock.decode(Data([0]), count: 0))
        // Every truncation and every corrupt length/presence must throw, never crash or return cells.
        for length in 0..<block.count {
            XCTAssertThrowsError(try CellBlock.decode(block.prefix(length), count: count), "prefix \(length)")
        }
        XCTAssertThrowsError(try CellBlock.decode(block, count: count + 1))
        XCTAssertThrowsError(try CellBlock.decode(block, count: count - 1))
        var extra = Data(block); extra.append(0)
        XCTAssertThrowsError(try CellBlock.decode(extra, count: count))
        var corrupt = Data(block); corrupt[14] = 0xff // presence with undefined bits
        XCTAssertThrowsError(try CellBlock.decode(corrupt, count: count))
        corrupt = Data(block); corrupt[15] = 0xff // text_len past the end of the block
        XCTAssertThrowsError(try CellBlock.decode(corrupt, count: count))
    }
}
