import AppKit
import XCTest
@testable import AkittyKit

extension WorkspaceTests {
    /// Stop a live shell in the middle of a terminal sequence. The second
    /// fragment comes from the original shell while no GUI owns the writer.
    private func contentFragments(_ id: UInt32, rgb: Data) throws -> (Data, Data) {
        let esc = "\u{1b}"
        let start = "\(esc)[?1049h\(esc)[2J\(esc)[HREADY-\(id)\(esc)[?25l"
        let style = "\(esc)[2;1H\(esc)[1;38;2;17;34;51;48;2;4;5;6m"
        let text = "界e\u{301}👩‍💻\(esc)[0m"
        let graphic = "\(esc)[4;1H\(esc)_Ga=T,f=24,s=1,v=1,i=9,c=2,r=1,C=1,z=1,q=2;"
        let payload = rgb.base64EncodedString()
        let link = "\(esc)]8;;https://example.org/\(id)\(esc)\\doc\(esc)]8;;\(esc)\\"
        let finish = "\(esc)[?2026h\(esc)[3;1H\(link)\(esc)[5;1HCOMMITTED-\(id)\(esc)[6;9H\(esc)[?2026l"
        let frame = Data((start + style + text + graphic + payload + esc + "\\" + finish).utf8)
        let cut: Int
        switch id {
        case 1: cut = (start + style).utf8.count + 1       // First byte of a wide character
        case 2: cut = (start + style).utf8.count - 3      // RGB parameter
        case 3: cut = (start + style + text + graphic).utf8.count + 2 // Partial image
        default: throw AkittyError.core("Unexpected test pane")
        }
        return (frame.prefix(cut), Data(frame.dropFirst(cut)))
    }

    @MainActor func testDetachedTabsFinishSplitUnicodeColorAndKittyUpdatesInTheirOriginalShells() async throws {
        let (app, helper, env) = try await newWorkspace(layouts: true)
        defer { app.windows.forEach { $0.window?.close() } }
        let owner = try XCTUnwrap(app.windows.last)
        let target = try XCTUnwrap(owner.workspace)
        let root = URL(fileURLWithPath: try XCTUnwrap(env["AKITTY_WORKSPACE_DIR"]))
        let client = WorkspaceClient(helper: helper, environment: env)
        func shellPID(_ file: String) async throws -> Int {
            let url = root.appendingPathComponent(file)
            for _ in 0..<200 {
                if let text = try? String(contentsOf: url, encoding: .utf8), text.hasSuffix("\n"),
                   let pid = Int(text.dropLast()), pid > 1 { return pid }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw AkittyError.core("No shell identity in \(file)")
        }
        try await waitForLayout(owner, count: 1)
        for n in 2...3 {
            owner.perform(.newTab)
            try await waitForLayout(owner, count: n)
        }
        var colors: [UInt32: Data] = [:], gates: [FileHandle] = []
        defer { for gate in gates { try? gate.close() } }
        func octal(_ bytes: Data) -> String { bytes.map { String(format: "\\%03o", UInt32($0)) }.joined() }
        for pane in owner.panes {
            let view = pane.terminal
            let id = try XCTUnwrap(view.session.workspacePane?.id)
            // The image ID is deliberately identical in all three panes.
            let rgb = Data([UInt8(id * 50), 100, 230])
            colors[id] = rgb
            let (first, second) = try contentFragments(id, rgb: rgb)
            // Only shell builtins between fragments. Launching cat or sleep
            // here can insert job-control diagnostics inside the APC body.
            let path = root.appendingPathComponent("gate-\(id)").path
            guard mkfifo(path, 0o600) == 0 else { throw AkittyError.core("Cannot create output gate") }
            let fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw AkittyError.core("Cannot open output gate") }
            gates.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            let script = """
                printf '\(octal(first))'
                echo $$ > before-\(id)
                read -r gate < gate-\(id)
                printf '\(octal(second))'
                echo $$ > after-\(id)
                read -r line
                """
            try script.write(to: root.appendingPathComponent("show-\(id)"), atomically: true, encoding: .utf8)
            view.send("cd '\(root.path)' && . ./show-\(id)\r")
        }
        XCTAssertEqual(Set(colors.keys), [1, 2, 3])
        var pids: [UInt32: Int] = [:]
        for pane in owner.panes {
            let id = try XCTUnwrap(pane.terminal.session.workspacePane?.id)
            pids[id] = try await shellPID("before-\(id)")
            let screen = try await waitForScreen(pane.terminal) { $0.alternate && $0.lines.first?.hasPrefix("READY-\(id)") == true }
            XCTAssertFalse(screen.text.contains("COMMITTED"))
            XCTAssertTrue(screen.images?.isEmpty != false)
        }
        XCTAssertEqual(Set(pids.values).count, 3)
        owner.window?.close()
        var detached = false
        for _ in 0..<200 {
            if try await client.list(host: nil).first?.attached == false { detached = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard detached else { throw AkittyError.core("Writer was still attached at the output gate") }
        for gate in gates { try gate.write(contentsOf: Data([10])) }
        for (id, expected) in pids {
            let observed = try await shellPID("after-\(id)")
            XCTAssertEqual(observed, expected)
        }
        let state = try await client.list(host: nil)
        XCTAssertEqual(state.first?.attached, false)
        let restored = try await reattach(app, helper: helper, env: env, target: target)
        XCTAssertEqual(restored.active?.session.workspacePane?.id, 3)
        XCTAssertEqual(restored.panes.count, 3)
        for pane in restored.panes {
            let view = pane.terminal
            let session = view.session
            let id = try XCTUnwrap(session.workspacePane?.id)
            let screen = try await waitForScreen(view) { $0.text.contains("COMMITTED-\(id)") }
            XCTAssertTrue(screen.alternate)
            XCTAssertFalse(screen.cursor.visible)
            XCTAssertEqual([screen.cursor.row, screen.cursor.col], [5, 8])
            XCTAssertFalse(screen.text.contains("\u{fffd}"))
            // The native grid retains wcwidth spacers. Both renderers
            // join the emoji without changing the following columns.
            let glyphs = screen.cells.filter { $0.row == 1 && $0.col < 7 }
            XCTAssertEqual(glyphs.map(\.text), ["界", "", "e\u{301}", "👩\u{200D}", "", "💻", ""])
            XCTAssertEqual(glyphs.map(\.col), Array(0...6))
            XCTAssertEqual(glyphs.map(\.wide), [true, false, false, true, false, true, false])
            XCTAssertTrue(glyphs.allSatisfy { $0.bold && $0.fg == [17, 34, 51] && $0.bg == [4, 5, 6] })
            let drawn = GlyphClusters.merge(glyphs).filter { !$0.text.isEmpty }
            XCTAssertEqual(drawn.map(\.text), ["界", "e\u{301}", "👩‍💻"])
            XCTAssertEqual(drawn.map(\.columns), [2, 1, 2])
            XCTAssertEqual(screen.links, ["https://example.org/\(id)"])
            XCTAssertEqual(screen.images?.count, 1)
            let placement = try XCTUnwrap(screen.images?.first, "Missing Kitty image in pane \(id)")
            XCTAssertEqual(placement.id, 9)
            XCTAssertEqual([placement.row, placement.col, placement.cols, placement.rows], [3, 0, 2, 1])
            let pixels = await Task.detached { session.imagePixels(9, width: 1, height: 1) }.value
            XCTAssertEqual(pixels, try XCTUnwrap(colors[id]) + Data([255]))
        }
        let session = try XCTUnwrap(restored.active).session
        let warning = try await Task.detached { try session.endWorkspace() }.value
        XCTAssertNil(warning)
        let remaining = try await client.list(host: nil)
        XCTAssertTrue(remaining.isEmpty)
    }
}
