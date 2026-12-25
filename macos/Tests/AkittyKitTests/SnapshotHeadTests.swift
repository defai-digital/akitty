import XCTest
@testable import AkittyKit

final class SnapshotHeadTests: XCTestCase {
    /// Snapshots compare through their encoding, which covers every field.
    private func wire(_ snapshot: Snapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(snapshot)
    }

    /// The reply head the app receives: everything before the binary cell block.
    private func head(_ session: TerminalSession, since: UInt64? = nil) throws -> Data {
        var request: [String: Any] = ["op": "snapshot", "id": session.id, "compact": true, "allow_shift": true, "cells": "binary"]
        if let since { request["since"] = since; request["links_delta"] = true }
        let data = try CoreBridge.raw(request)
        return Data(data[..<(try XCTUnwrap(data.firstIndex(of: 0)))])
    }

    /// Real replies covering every field the core can send, in full and partial form.
    private func realHeads() throws -> [Data] {
        let session = try TerminalSession(cols: 40, rows: 8, headless: true)
        defer { try? session.close() }
        var heads = [try head(session)]
        let screens = [
            "plain \u{1b}[1mbold\u{1b}[0m quote \" backslash \\ slash / 漢字 👨\u{200D}👩\u{200D}👧 e\u{301}",
            "\u{1b}]8;;https://example.com/a?b=\"c\"\u{7}link\u{1b}]8;;\u{7}\u{1b}]2;title \"é\" \\ 漢\u{7}",
            "\u{1b}[?1h\u{1b}[?67h\u{1b}[?1003;1006;1004;2004h\u{1b}[>5u\u{1b}[?25l",
            String(repeating: "wraps onto the next row ", count: 5) + String(repeating: "界", count: 45),
            "\u{1b}]7501;state=working:id=build:app=cargo:progress=40\u{7}\u{1b}]7501;state=blocked:id=ask:kind=question\u{7}",
            "\u{1b}]7;file:///tmp/a%20b\u{7}\u{1b}]133;A\u{7}\u{7}",
            "\u{1b}]52;c;aGVsbG8gIndvcmxkIg==\u{7}",
            (0..<30).map { "scrolled \($0)\r\n" }.joined(),
            "two more\r\nlines\r\n",
            "\u{1b}_Ga=T,f=32,s=1,v=1,i=7;/////w==\u{1b}\\",
            "\u{1b}[?1049h\u{1b}[?1007lalternate",
        ]
        for text in screens {
            _ = try session.call("feed", ["text": text])
            let next = try head(session, since: XCTUnwrap(SnapshotReply.decoded(from: XCTUnwrap(heads.last))).revision)
            heads.append(next)
            heads.append(try head(session))
        }
        _ = try session.call("chrome", ["status": ["text": "busy", "tone": "info"], "mark": "busy", "progress": 0.5])
        heads.append(try head(session))
        return heads
    }

    func testReadsEveryRealReplyExactlyAsJSONDecoderDoes() throws {
        let heads = try realHeads()
        var present: Set<String> = []
        for data in heads {
            let text = String(decoding: data, as: UTF8.self)
            // A nil here means the core sends something this reader does not know, so every update pays for JSONDecoder.
            let read = try XCTUnwrap(SnapshotHead.decode(data), text)
            XCTAssertEqual(try wire(read), try wire(XCTUnwrap(SnapshotReply.decoded(from: data))), text)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for (key, value) in try XCTUnwrap(object["data"] as? [String: Any]) where (value as? [Any])?.isEmpty != true && !(value is NSNull) { present.insert(key) }
        }
        // The comparison above only means something for fields that held a value at least once.
        XCTAssertTrue(present.isSuperset(of: ["cells_binary", "wrapped", "wrap_padding", "links", "links_base", "images", "clipboard",
                                              "chrome", "shell", "control", "program_status", "partial", "dirty", "shift"]), "\(present.sorted())")
    }

    func testDamagedRepliesAreNeverReadDifferentlyFromJSONDecoder() throws {
        var random = SystemRandomNumberGenerator()
        let bytes = Array(#"{}[]",:\0123456789-+.eEtruefalsn u/"#.utf8) + [0x00, 0x1f, 0x7f, 0x80, 0xc3, 0xff]
        var accepted = 0
        for data in try realHeads() {
            for _ in 0..<150 {
                var damaged = data
                let position = Int.random(in: 0..<damaged.count, using: &random)
                switch Int.random(in: 0..<4, using: &random) {
                case 0: damaged[position] = bytes.randomElement(using: &random)!
                case 1: damaged.remove(at: position)
                case 2: damaged.insert(bytes.randomElement(using: &random)!, at: position)
                default: damaged = damaged.prefix(position)
                }
                guard let read = SnapshotHead.decode(damaged) else { continue }
                accepted += 1
                let text = String(decoding: damaged, as: UTF8.self)
                let expected = try XCTUnwrap(try? SnapshotReply.decoded(from: damaged), "JSONDecoder refuses \(text)")
                XCTAssertEqual(try wire(read), try wire(expected), text)
            }
        }
        XCTAssertGreaterThan(accepted, 100, "too few damaged replies stayed readable to compare")
    }

    func testAnythingUnexpectedIsLeftToJSONDecoder() throws {
        let session = try TerminalSession(cols: 10, rows: 2, headless: true)
        defer { try? session.close() }
        let good = String(decoding: try head(session), as: UTF8.self)
        XCTAssertNotNil(SnapshotHead.decode(Data(good.utf8)))
        func changed(_ old: String, _ new: String) throws -> Data {
            XCTAssertTrue(good.contains(old), old)
            return Data(good.replacingOccurrences(of: old, with: new).utf8)
        }
        for data in [
            Data(), Data(#"{"version":1,"ok":false,"error":"boom"}"#.utf8), Data(#"{"version":1,"ok":true,"data":{"changed":false}}"#.utf8),
            try changed(#""version":1,"ok""#, #""version":2,"ok""#), try changed(#""rows":2"#, #""rows":2,"rows":2"#),
            try changed(#""rows":2"#, #""rows":2,"later":1"#), try changed(#""rows":2,"#, ""), try changed(#""rows":2"#, #""rows":2.0"#),
            try changed(#""rows":2"#, #""rows":null"#), try changed(#""cells":[]"#, #""cells":[[0,0,"a",1,2,0]]"#),
            try changed(#""kitty_flags":0"#, #""kitty_flags":256"#), Data((good + "x").utf8), Data(good.dropLast().utf8),
        ] { XCTAssertNil(SnapshotHead.decode(data), String(decoding: data, as: UTF8.self)) }
    }
}
