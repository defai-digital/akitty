import XCTest
@testable import AkittyKit

final class HotpathProbe: XCTestCase {
    func time(_ label: String, _ n: Int, _ body: () throws -> Void) rethrows {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<n { try body() }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 / Double(n)
        print("PROBE \(label): \(String(format: "%.2f", ms)) ms")
    }
    /// Opt-in benchmark: `AKITTY_HOTPATH_PROBE=1 AKITTY_RUST_LIB_DIR=<repo>/target/release swift test -c release --filter HotpathProbe`.
    func testProbe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AKITTY_HOTPATH_PROBE"] == "1", "benchmark")
        let cols = 200, rows = 50
        let session = try TerminalSession(cols: cols, rows: rows, headless: true)
        defer { try? session.close() }
        var text = "\u{1b}[H"
        for r in 0..<rows {
            text += "\u{1b}[\(r + 1);1H\u{1b}[3\(r % 7 + 1)m"
            for c in 0..<cols { text.unicodeScalars.append(UnicodeScalar(UInt8(97 + (r + c) % 26))) }
        }
        _ = try session.call("feed", ["text": text])
        try time("raw CoreBridge.call(snapshot) incl. parse+reserialize", 30) { _ = try session.call("snapshot", ["compact": true]) }
        try time("session.snapshot() (single-pass decode)", 30) { _ = try session.snapshot() }
        let snapshot = try XCTUnwrap(try session.snapshot())
        let data = try session.call("snapshot", ["compact": true])
        try time("JSONDecoder.decode(Snapshot) alone", 30) { _ = try JSONDecoder().decode(Snapshot.self, from: data) }
        let cell = CGSize(width: 8, height: 18), size = CGSize(width: 1616, height: 916)
        try time("GridRasterizer.make 200x50 @2x", 20) {
            _ = try GridRasterizer.make(snapshot: snapshot, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        }
        // The typing case: one changed row on a full screen, held snapshot as the baseline.
        var held = try XCTUnwrap(try session.snapshot())
        var toggle = 0
        try time("typing one character on a full screen: snapshot(since:base:)", 50) {
            toggle += 1
            _ = try session.call("feed", ["text": "\u{1b}[1;1H\(toggle % 2 == 0 ? "x" : "y")"])
            held = try XCTUnwrap(try session.snapshot(since: held.revision, base: held))
        }
        // The idle case: nothing changed, so every idle poll gets the short "unchanged" reply.
        let idle = try XCTUnwrap(try session.snapshot())
        try time("idle poll: snapshot(since:) unchanged", 200) { XCTAssertNil(try session.snapshot(since: idle.revision, base: idle)) }
        // Persistent rasterizer and atlas composer: a full frame, then a typing frame that repaints one row.
        let stateful = GridRasterizer()
        var typed = try XCTUnwrap(try session.snapshot())
        let composer = TextComposer()
        _ = try XCTUnwrap(composer.compose(snapshot: typed, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cell: cell, cjkFontName: "", appearance: .standard))
        try time("TextComposer.compose full (warm atlas)", 50) {
            _ = try XCTUnwrap(composer.compose(snapshot: typed, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cell: cell, cjkFontName: "", appearance: .standard))
        }
        try time("TextComposer.compose one damaged row (warm atlas)", 100) {
            _ = try XCTUnwrap(composer.compose(snapshot: typed, damage: [0], size: size, scale: 2, fontName: "Menlo", fontSize: 13, cell: cell, cjkFontName: "", appearance: .standard))
        }
        _ = try stateful.render(snapshot: typed, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        try time("GridRasterizer.render full (warm glyph cache)", 20) {
            _ = try stateful.render(snapshot: typed, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        }
        var frame = try stateful.render(snapshot: typed, damage: [], size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        var flip = 0
        try time("GridRasterizer.render typing frame (1 row)", 50) {
            flip += 1
            _ = try session.call("feed", ["text": "\u{1b}[1;1H\(flip % 2 == 0 ? "x" : "y")"])
            typed = try XCTUnwrap(try session.snapshot(since: typed.revision, base: typed))
            frame = try stateful.render(snapshot: typed, damage: Set(typed.dirty ?? []), size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        }
        try MainActor.assumeIsolated {
            guard let presenter = try? MetalPresenter() else { return }
            try presenter.update(bitmap: frame.context, damage: nil)
            try time("MetalPresenter.update full upload", 30) { try presenter.update(bitmap: frame.context, damage: nil) }
            let rows = 0..<Int(18 * 2 + 16)
            try time("MetalPresenter.update one-row damage", 30) { try presenter.update(bitmap: frame.context, damage: rows) }
        }
        // Mostly blank screen with a cursor line, the usual shell case.
        let quiet = try TerminalSession(cols: cols, rows: rows, headless: true)
        defer { try? quiet.close() }
        _ = try quiet.call("feed", ["text": "$ ls -la\r\ntotal 8\r\n$ "])
        let small = try XCTUnwrap(try quiet.snapshot())
        try time("session.snapshot() mostly blank", 30) { _ = try quiet.snapshot() }
        try time("GridRasterizer.make mostly blank", 20) {
            _ = try GridRasterizer.make(snapshot: small, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
        }
    }

    /// Streaming output: every frame scrolls the full screen by a line or a few, as `cat` of a large file or a build log
    /// does. Each frame takes the scrolled partial snapshot, merges its damage as the view does, and composes with the
    /// scroll so moved rows are translated rather than re-encoded.
    func testScrollProbe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AKITTY_HOTPATH_PROBE"] == "1", "benchmark")
        let cols = 200, rows = 50
        let session = try TerminalSession(cols: cols, rows: rows, headless: true)
        defer { try? session.close() }
        func line(_ n: Int) -> String {
            "\u{1b}[3\(n % 7 + 1)m" + String((0..<cols - 1).map { Character(UnicodeScalar(UInt8(97 + (n + $0) % 26))) }) + "\u{1b}[m"
        }
        _ = try session.call("feed", ["text": (0..<rows).map(line).joined(separator: "\r\n")])
        let cell = CGSize(width: 8, height: 18), size = CGSize(width: 1616, height: 916)
        let composer = TextComposer()
        var held = try XCTUnwrap(try session.snapshot())
        _ = try XCTUnwrap(composer.compose(snapshot: held, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13, cell: cell, cjkFontName: "", appearance: .standard))
        for perFrame in [1, 3] {
            var n = rows, snapshotTime = 0.0, composeTime = 0.0, scanned = 0
            let frames = 200
            for _ in 0..<frames {
                let text = (0..<perFrame).map { _ in n += 1; return "\r\n" + line(n) }.joined()
                _ = try session.call("feed", ["text": text])
                var start = DispatchTime.now().uptimeNanoseconds
                held = try XCTUnwrap(try session.snapshot(since: held.revision, base: held))
                snapshotTime += Double(DispatchTime.now().uptimeNanoseconds - start)
                // The probe measures the scrolled-partial path; a full snapshot would time something else.
                XCTAssertEqual(held.shift, perFrame, "the core answered a scrolled partial")
                var damage = GridDamage(rows: [])
                damage.merge(held)
                start = DispatchTime.now().uptimeNanoseconds
                _ = try XCTUnwrap(composer.compose(snapshot: held, damage: damage.rows, size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                                   cell: cell, cjkFontName: "", appearance: .standard, scroll: damage.scroll))
                composeTime += Double(DispatchTime.now().uptimeNanoseconds - start)
                scanned += composer.eligibilityScannedRows
            }
            print("PROBE scroll \(perFrame) line(s) per frame: snapshot(since:base:) \(String(format: "%.2f", snapshotTime / 1e6 / Double(frames))) ms, compose \(String(format: "%.2f", composeTime / 1e6 / Double(frames))) ms, eligibility rows scanned \(scanned / frames)")
        }
    }

    /// Replay the background producer from the native probe without a key window. The clock covers
    /// snapshot, merge, raster and resource updates. GPU execution and presentation are separate.
    @MainActor func testMixedUnicodeScrollProbe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AKITTY_HOTPATH_PROBE"] == "1", "benchmark")
        let presenter: MetalPresenter
        do { presenter = try MetalPresenter() } catch { throw XCTSkip("Metal unavailable: \(error)") }
        let cols = 83, rows = 21, samples = 200
        let cell = CGSize(width: 8, height: 20), size = CGSize(width: 680, height: 450)
        let grid = GridGeometry(cols: cols, rows: rows, cell: cell, scale: 2)
        func line(_ n: Int) -> String {
            String(format: "%08d ", n) + "\u{1b}[38;2;90;180;240m漢字かな한글 👩🏽‍💻 e\u{301} log output\u{1b}[0m"
        }
        for count in [4, 32] {
            let session = try TerminalSession(cols: cols, rows: rows, headless: true, scrollback: 512)
            defer { try? session.close() }
            _ = try session.call("feed", ["text": (0..<rows).map(line).joined(separator: "\r\n")])
            var held = try XCTUnwrap(session.snapshot())
            let composer = TextComposer(), bitmap = GridRasterizer()
            var timings: [UInt64] = [], bytes = 0, atlasFrames = 0
            presenter.onUpload = { n, _, _ in bytes += n }
            for i in -30..<samples {
                let n = rows + (i + 30) * count
                _ = try session.call("feed", ["text": (n..<(n + count)).map { "\r\n" + line($0) }.joined()])
                if i == 0 { bytes = 0 }
                let start = DispatchTime.now().uptimeNanoseconds
                held = try XCTUnwrap(session.snapshot(since: held.revision, base: held))
                var change = GridDamage(rows: [])
                change.merge(held)
                if let frame = composer.compose(snapshot: held, damage: change.rows, size: size, scale: 2, fontName: "Menlo",
                                                fontSize: 13, cell: cell, cjkFontName: "", appearance: .standard, scroll: change.scroll) {
                    try presenter.updateText(frame, grid: grid)
                    if i >= 0 { atlasFrames += 1 }
                } else {
                    let frame = try bitmap.render(snapshot: held, damage: change.rows, scroll: change.scroll, size: size,
                                                  scale: 2, fontName: "Menlo", fontSize: 13, cellSize: cell, composition: "")
                    try presenter.update(bitmap: frame.context, damage: frame.damage)
                }
                if i >= 0 { timings.append(DispatchTime.now().uptimeNanoseconds - start) }
                XCTAssertEqual(held.shift ?? 0, count < rows ? count : 0)
            }
            timings.sort()
            let micros = Double(timings[(samples - 1) / 2]) / 1_000
            print("UNICODE lines=\(count) frames=\(samples) atlas=\(atlasFrames) bytes/frame=\(bytes / samples) median_us=\(micros)")
        }
    }

    /// Geometric text uses the same full and incremental measurements as the ASCII probe. Before geometric atlas
    /// support the composer reports its fallback; afterwards both paths can be compared from this same output.
    func testGeometricProbe() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AKITTY_HOTPATH_PROBE"] == "1", "benchmark")
        let cols = 200, rows = 50
        let session = try TerminalSession(cols: cols, rows: rows, headless: true)
        defer { try? session.close() }
        let glyphs = Array("╭─┬─╮│█▓▒░⠿⠋⠙⠸⣿⣷⣦╰─┴─╯")
        var text = "\u{1b}[?25l"
        for row in 0..<rows {
            text += "\u{1b}[\(row + 1);1H\u{1b}[3\(row % 7 + 1)m"
            for col in 0..<cols { text.append(glyphs[(row + col) % glyphs.count]) }
        }
        _ = try session.call("feed", ["text": text])
        let snapshot = try XCTUnwrap(try session.snapshot())
        let cell = CGSize(width: 8, height: 18), size = CGSize(width: 1616, height: 916)
        let rasterizer = GridRasterizer()
        _ = try rasterizer.render(snapshot: snapshot, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                  cellSize: cell, composition: "")
        try time("geometric GridRasterizer.render full (warm)", 20) {
            _ = try rasterizer.render(snapshot: snapshot, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                      cellSize: cell, composition: "")
        }
        try time("geometric GridRasterizer.render one damaged row (warm)", 100) {
            _ = try rasterizer.render(snapshot: snapshot, damage: [0], size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                      cellSize: cell, composition: "")
        }
        let composer = TextComposer()
        let initial = composer.compose(snapshot: snapshot, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                       cell: cell, cjkFontName: "", appearance: .standard)
        print("PROBE geometric atlas eligible: \(initial != nil)")
        guard initial != nil else { return }
        try time("geometric TextComposer.compose full (warm atlas)", 50) {
            _ = try XCTUnwrap(composer.compose(snapshot: snapshot, damage: nil, size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                               cell: cell, cjkFontName: "", appearance: .standard))
        }
        try time("geometric TextComposer.compose one damaged row (warm atlas)", 100) {
            _ = try XCTUnwrap(composer.compose(snapshot: snapshot, damage: [0], size: size, scale: 2, fontName: "Menlo", fontSize: 13,
                                               cell: cell, cjkFontName: "", appearance: .standard))
        }
        print("PROBE geometric atlas entries: \(composer.atlasEntries), resets: \(composer.atlasResets), suspended: \(composer.isSuspended)")
    }
}
